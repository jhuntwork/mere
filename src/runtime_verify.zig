//! `mere store verify --runtime`: whether each dynamic executable a
//! generation exposes would find, among the libraries its startup loads,
//! every symbol its objects need. Files are read; nothing in the generation
//! is run.
//!
//! The loader is modelled as musl's for an ordinary exec: each object's
//! DT_RUNPATH, else DT_RPATH, with `$ORIGIN`, then the search paths of the
//! objects that needed it, then /lib, /usr/local/lib and /usr/lib under the
//! generation. Each executable gets its own graph, so a library elsewhere
//! in the generation cannot satisfy a symbol by exporting it. Plugins,
//! LD_LIBRARY_PATH and the loader's path file are not modelled, and a
//! symbol found proves nothing about its ABI: the findings are advisory.

const std = @import("std");
const path = @import("path.zig");
const elf = @import("runtime_elf.zig");
const Allocator = std.mem.Allocator;
const join = std.fs.path.join;

/// The directories under a generation whose files are entries.
const entry_directories = [_][]const u8{ "bin", "sbin", "usr/bin", "usr/sbin" };
/// musl's default library path.
const default_library_directories = [_][]const u8{ "lib", "usr/local/lib", "usr/lib" };
/// Larger objects are reported as incomplete rather than read whole.
const max_object_bytes = 512 * 1024 * 1024;
/// musl's loader answers `lib<name>.` followed by anything, for these
/// names, with itself, without searching: they are all libc.
const loader_provided = [_][]const u8{ "c", "pthread", "rt", "m", "dl", "util", "xnet" };
/// The file under the default library directories that is the loader's
/// libc.
const libc_name = "libc.so";
/// As the kernel's limit on links followed in one lookup.
const max_links = 40;

pub const Diagnostic = struct {
    pub const Kind = enum {
        /// An object needs a symbol that nothing in the entry's startup
        /// exports.
        missing_symbol,
        /// The symbol is exported, but not at the GNU version the object
        /// requires. musl binds by name alone, so this does not stop a
        /// start under musl; it says the object was built against another
        /// release of the library.
        version_not_found,
        /// The entry's startup could not be fully read, so its symbols
        /// were not compared; or an entry directory could not be listed.
        incomplete,
    };

    kind: Kind,
    /// The executable, as the generation exposes it; for a directory that
    /// could not be listed, the directory.
    entry: []const u8,
    /// The object that needs the symbol or library; null when the entry
    /// itself could not be read.
    object: ?[]const u8 = null,
    /// For `missing_symbol` and `version_not_found`.
    symbol: ?[]const u8 = null,
    /// For `version_not_found`: the version required.
    version: ?[]const u8 = null,
    /// For `incomplete`: a needed library that no search path holds.
    library: ?[]const u8 = null,
    /// For `incomplete` without `library`: why the startup could not be
    /// read.
    reason: ?[]const u8 = null,
};

pub const Report = struct {
    arena: std.heap.ArenaAllocator,
    /// Dynamic executables inspected, counted once per generation.
    checked: usize = 0,
    diagnostics: std.ArrayList(Diagnostic) = .empty,

    pub fn init(allocator: Allocator) Report {
        return .{ .arena = .init(allocator) };
    }

    pub fn deinit(self: *Report) void {
        self.arena.deinit();
        self.* = undefined;
    }

    /// Record a finding, copying its strings.
    pub fn add(self: *Report, diagnostic: Diagnostic) error{OutOfMemory}!void {
        const a = self.arena.allocator();
        var copy = diagnostic;
        copy.entry = try a.dupe(u8, diagnostic.entry);
        inline for (.{ "object", "symbol", "version", "library", "reason" }) |field| {
            if (@field(diagnostic, field)) |text| @field(copy, field) = try a.dupe(u8, text);
        }
        try self.diagnostics.append(a, copy);
    }
};

/// Where `file` leads, following every link as the loader would. An
/// absolute target under /mere is read from `mere_root`, the root whose
/// `mere` directory is selected: profile links name /mere/store whichever
/// root holds them.
fn resolve(a: Allocator, mere_root: []const u8, file: []const u8) ![]const u8 {
    const io = path.currentIo();
    // Components still to walk, the next one last.
    var pending: std.ArrayList([]const u8) = .empty;
    try pushComponents(a, &pending, file);
    var current: []const u8 = "/";
    var links: usize = 0;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    while (pending.pop()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".")) continue;
        if (std.mem.eql(u8, part, "..")) {
            current = std.fs.path.dirname(current) orelse "/";
            continue;
        }
        const candidate = try join(a, &.{ current, part });
        const len = std.Io.Dir.cwd().readLink(io, candidate, &buf) catch |err| switch (err) {
            error.NotLink => {
                current = candidate;
                continue;
            },
            else => return err,
        };
        links += 1;
        if (links > max_links) return error.SymLinkLoop;
        const target = try a.dupe(u8, buf[0..len]);
        if (std.fs.path.isAbsolute(target)) {
            current = "/";
            const under_mere = std.mem.eql(u8, target, "/mere") or std.mem.startsWith(u8, target, "/mere/");
            try pushComponents(a, &pending, if (under_mere) try join(a, &.{ mere_root, target }) else target);
        } else {
            try pushComponents(a, &pending, target);
        }
    }
    return current;
}

fn pushComponents(a: Allocator, pending: *std.ArrayList([]const u8), file: []const u8) !void {
    var parts: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, file, '/');
    while (it.next()) |part| try parts.append(a, part);
    var i = parts.items.len;
    while (i > 0) {
        i -= 1;
        try pending.append(a, parts.items[i]);
    }
}

/// Each object read once per generation, by resolved path. Objects that are
/// not ELF are null.
const Cache = struct {
    arena: Allocator,
    /// For the file's bytes, which are freed once read.
    scratch: Allocator,
    objects: std.StringHashMap(?elf.Object),

    fn load(self: *Cache, real: []const u8) !?elf.Object {
        if (self.objects.get(real)) |object| return object;
        const io = path.currentIo();
        const stat = try std.Io.Dir.cwd().statFile(io, real, .{});
        if (stat.kind != .file) return error.NotRegularFile;
        const file = try path.openExistingFile(real);
        defer file.close(io);
        var magic: [4]u8 = undefined;
        if (try file.readPositionalAll(io, &magic, 0) != magic.len or !std.mem.eql(u8, &magic, std.elf.MAGIC)) return null;
        if (stat.size > max_object_bytes) return error.ObjectTooLarge;
        const bytes = try self.scratch.alloc(u8, stat.size);
        defer self.scratch.free(bytes);
        if (try file.readPositionalAll(io, bytes, 0) != bytes.len) return error.ShortRead;
        const object = try elf.inspect(self.arena, bytes);
        try self.objects.put(try self.arena.dupe(u8, real), object);
        return object;
    }
};

/// An object in an entry's startup.
const Node = struct {
    /// Where it resolves to: its identity.
    real: []const u8,
    /// The path it was found at, which `$ORIGIN` names the directory of.
    opened: []const u8,
    object: elf.Object,
    /// The search paths of the objects that needed it.
    inherited: []const []const u8 = &.{},
};

/// Where the libraries `node` needs are looked for before the defaults.
fn searchDirectories(a: Allocator, generation: []const u8, mere_root: []const u8, node: Node) ![]const []const u8 {
    const paths = node.object.runpath orelse node.object.rpath orelse return node.inherited;
    var dirs: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, paths, ':');
    while (it.next()) |item| {
        // musl skips an empty component.
        if (item.len == 0) continue;
        const dir = if (std.mem.startsWith(u8, item, "/")) dir: {
            var parts = std.mem.splitScalar(u8, item, '/');
            while (parts.next()) |part| if (std.mem.eql(u8, part, "..")) return error.UnsupportedSearchPath;
            const under_mere = std.mem.eql(u8, item, "/mere") or std.mem.startsWith(u8, item, "/mere/");
            break :dir try join(a, &.{ if (under_mere) mere_root else generation, item[1..] });
        } else if (std.mem.startsWith(u8, item, "$ORIGIN") or std.mem.startsWith(u8, item, "${ORIGIN}")) dir: {
            const token_len: usize = if (item[1] == '{') "${ORIGIN}".len else "$ORIGIN".len;
            const rest = item[token_len..];
            if (rest.len > 0 and rest[0] != '/') return error.UnsupportedSearchPath;
            const origin = std.fs.path.dirname(node.opened) orelse return error.UnsupportedSearchPath;
            break :dir if (rest.len <= 1) try a.dupe(u8, origin) else try join(a, &.{ origin, rest[1..] });
        } else return error.UnsupportedSearchPath;
        if (std.mem.indexOfScalar(u8, dir, '$') != null) return error.UnsupportedSearchPath;
        try dirs.append(a, dir);
    }
    try dirs.appendSlice(a, node.inherited);
    return dirs.items;
}

fn providedByLoader(name: []const u8) bool {
    if (!std.mem.startsWith(u8, name, "lib")) return false;
    const rest = name[3..];
    for (loader_provided) |reserved| {
        if (rest.len > reserved.len and std.mem.startsWith(u8, rest, reserved) and rest[reserved.len] == '.') return true;
    }
    return false;
}

const Found = struct { opened: []const u8, real: []const u8 };

fn locate(a: Allocator, mere_root: []const u8, dirs: []const []const u8, name: []const u8) !?Found {
    for (dirs) |dir| {
        const candidate = try join(a, &.{ dir, name });
        const real = resolve(a, mere_root, candidate) catch |err| switch (err) {
            // As musl's loader, go on past a directory that cannot hold it.
            error.FileNotFound, error.NotDir, error.AccessDenied, error.NameTooLong => continue,
            else => return err,
        };
        return .{ .opened = candidate, .real = real };
    }
    return null;
}

/// Load the startup graph of `entry`, then compare what its objects import
/// with what they export.
fn checkEntry(a: Allocator, cache: *Cache, generation: []const u8, mere_root: []const u8, entry: []const u8, first: Node, report: *Report) !void {
    var queue: std.ArrayList(Node) = .empty;
    try queue.append(a, first);
    var seen = std.StringHashMap(void).init(a);
    try seen.put(first.real, {});
    var defaults: [default_library_directories.len][]const u8 = undefined;
    for (default_library_directories, &defaults) |dir, *slot| slot.* = try join(a, &.{ generation, dir });
    var i: usize = 0;
    while (i < queue.items.len) : (i += 1) {
        const node = queue.items[i];
        // A search path the loader never reads cannot make an entry
        // incomplete.
        if (node.object.needed.items.len == 0) continue;
        const dirs = try searchDirectories(a, generation, mere_root, node);
        for (node.object.needed.items) |name| {
            if (name.len == 0 or std.mem.indexOfScalar(u8, name, '/') != null) return error.UnsupportedDependency;
            const found_or_null = if (providedByLoader(name))
                try locate(a, mere_root, &defaults, libc_name)
            else
                try locate(a, mere_root, dirs, name) orelse try locate(a, mere_root, &defaults, name);
            const found = found_or_null orelse {
                // Without the library, an absent symbol proves nothing.
                return report.add(.{ .kind = .incomplete, .entry = entry, .object = node.real, .library = name });
            };
            if ((try seen.getOrPut(found.real)).found_existing) continue;
            const object = try cache.load(found.real) orelse return error.NotElf;
            if (object.machine != first.object.machine) return error.WrongMachine;
            try queue.append(a, .{ .real = found.real, .opened = found.opened, .object = object, .inherited = dirs });
        }
    }
    try compare(a, entry, queue.items, report);
}

/// Exported names, and names at versions, of a set of objects.
const Exports = struct {
    names: std.StringHashMap(void),
    versions: std.StringHashMap(void),

    fn of(a: Allocator, nodes: []const Node) !Exports {
        var result = Exports{ .names = .init(a), .versions = .init(a) };
        for (nodes) |node| {
            for (node.object.exports.items) |symbol| {
                try result.names.put(symbol.name, {});
                if (symbol.version) |version| try result.versions.put(try versionKey(a, symbol.name, version), {});
            }
        }
        return result;
    }

    fn check(self: *const Exports, a: Allocator, entry: []const u8, node: Node, symbol: elf.Symbol, report: *Report) !void {
        if (!self.names.contains(symbol.name)) {
            try report.add(.{ .kind = .missing_symbol, .entry = entry, .object = node.real, .symbol = symbol.name });
        } else if (symbol.version) |version| {
            if (!self.versions.contains(try versionKey(a, symbol.name, version))) {
                try report.add(.{ .kind = .version_not_found, .entry = entry, .object = node.real, .symbol = symbol.name, .version = version });
            }
        }
    }
};

/// `nodes[0]` is the executable. Imports are looked up in every object;
/// copied data only in the libraries, since the executable's own copy is
/// what the loader fills.
fn compare(a: Allocator, entry: []const u8, nodes: []const Node, report: *Report) !void {
    const all = try Exports.of(a, nodes);
    const libraries = try Exports.of(a, nodes[1..]);
    for (nodes) |node| {
        for (node.object.imports.items) |symbol| try all.check(a, entry, node, symbol, report);
        for (node.object.copies.items) |symbol| try libraries.check(a, entry, node, symbol, report);
    }
}

/// ELF names end at a NUL, so it cannot occur in either part.
fn versionKey(a: Allocator, name: []const u8, version: []const u8) ![]const u8 {
    return std.mem.concat(a, u8, &.{ name, "\x00", version });
}

/// Check every dynamic executable the generation at `generation` exposes.
/// `mere_root` is the selected root, under which /mere link targets are
/// read. Findings go to `report`, including what could not be read: the
/// check is advisory, so only running out of memory is an error.
pub fn inspectGeneration(allocator: Allocator, mere_root: []const u8, generation: []const u8, report: *Report) error{OutOfMemory}!void {
    var storage = std.heap.ArenaAllocator.init(allocator);
    defer storage.deinit();
    const a = storage.allocator();
    var cache = Cache{ .arena = a, .scratch = allocator, .objects = std.StringHashMap(?elf.Object).init(a) };
    var seen = std.StringHashMap(void).init(a);
    for (entry_directories) |sub| {
        const base = try join(a, &.{ generation, sub });
        inspectDirectory(a, allocator, &cache, &seen, mere_root, generation, base, report) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => try report.add(.{ .kind = .incomplete, .entry = base, .reason = @errorName(err) }),
        };
    }
}

/// Check the entries of one entry directory, which may itself be a link.
/// An entry is named by its path under the generation, whatever it
/// resolves to.
fn inspectDirectory(
    a: Allocator,
    allocator: Allocator,
    cache: *Cache,
    seen: *std.StringHashMap(void),
    mere_root: []const u8,
    generation: []const u8,
    base: []const u8,
    report: *Report,
) !void {
    const real_base = resolve(a, mere_root, base) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    var dir = try path.openExistingDir(real_base);
    defer dir.close(path.currentIo());
    var it = dir.iterate();
    while (try it.next(path.currentIo())) |item| {
        if (item.kind != .file and item.kind != .sym_link) continue;
        const entry = try join(a, &.{ base, item.name });
        const real = resolve(a, mere_root, entry) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            try report.add(.{ .kind = .incomplete, .entry = entry, .reason = @errorName(err) });
            continue;
        };
        // An executable linked under several names is checked once.
        if ((try seen.getOrPut(real)).found_existing) continue;
        const object = cache.load(real) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            try report.add(.{ .kind = .incomplete, .entry = entry, .reason = @errorName(err) });
            continue;
        } orelse continue;
        report.checked += 1;
        var scope = std.heap.ArenaAllocator.init(allocator);
        defer scope.deinit();
        // An exec starts from the executable's resolved path; libraries
        // keep the path they were found at, for `$ORIGIN`.
        checkEntry(scope.allocator(), cache, generation, mere_root, entry, .{ .real = real, .opened = real, .object = object }, report) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            try report.add(.{ .kind = .incomplete, .entry = entry, .object = real, .reason = @errorName(err) });
        };
    }
}

test "runtime version mismatch and DSO origin" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var app = elf.Object{ .machine = .X86_64 };
    try app.imports.append(a, .{ .name = "call", .version = "V2" });
    var lib = elf.Object{ .machine = .X86_64, .runpath = "$ORIGIN/private", .rpath = "/ignored" };
    try lib.exports.append(a, .{ .name = "call", .version = "V1" });
    const provider = Node{ .real = "/store/lib.so", .opened = "/gen/lib/lib.so", .object = lib };
    const dirs = try searchDirectories(a, "/gen", "/", provider);
    try std.testing.expectEqualStrings("/gen/lib/private", dirs[0]);
    var report: Report = .init(std.testing.allocator);
    defer report.deinit();
    try compare(a, "daemon", &.{ Node{ .real = "daemon", .opened = "daemon", .object = app }, provider }, &report);
    try std.testing.expectEqual(@as(usize, 1), report.diagnostics.items.len);
    const found = report.diagnostics.items[0];
    try std.testing.expectEqual(Diagnostic.Kind.version_not_found, found.kind);
    try std.testing.expectEqualStrings("call", found.symbol.?);
    try std.testing.expectEqualStrings("V2", found.version.?);
}

// Section-backed inputs independent of the host compiler and profile.
const Fixture = struct {
    bytes: [640]u8 = @splat(0),
    fn put(self: *Fixture, comptime T: type, pos: usize, value: T) void {
        std.mem.writeInt(T, self.bytes[pos..][0..@sizeOf(T)], value, .little);
    }
    fn section(self: *Fixture, index: usize, kind: u32, offset: u64, len: u64, link: u32) void {
        const pos = 64 + 64 * index;
        self.put(u32, pos + 4, kind);
        self.put(u64, pos + 24, offset);
        self.put(u64, pos + 32, len);
        self.put(u32, pos + 40, link);
    }
    /// A consumer needs libprobe.so.1 and imports `extra` through a RELA
    /// relocation; a provider has the SONAME libprobe.so.1 and exports
    /// `extra`.
    fn make(consumer: bool) Fixture {
        var f = Fixture{};
        @memcpy(f.bytes[0..6], "\x7fELF\x02\x01");
        f.put(u16, 18, 62);
        f.put(u64, 40, 64);
        f.put(u16, 58, 64);
        f.put(u16, 60, 5);
        f.section(1, 3, 384, 64, 0);
        const strings = "\x00libprobe.so.1\x00extra\x00common\x00";
        @memcpy(f.bytes[384..][0..strings.len], strings);
        f.section(2, 11, 448, 48, 1);
        f.put(u64, 64 * 4 - 8, 24);
        f.put(u32, 472, 15);
        f.bytes[476] = 0x12;
        f.put(u16, 478, if (consumer) 0 else 1);
        f.section(3, 6, 496, 32, 1);
        f.put(u64, 496, if (consumer) 1 else 14);
        f.put(u64, 504, 1);
        f.section(4, 4, 528, if (consumer) 24 else 0, 2);
        f.put(u32, 540, 1);
        return f;
    }
    fn write(self: *const Fixture, dir: std.Io.Dir, name: []const u8) !void {
        const file = try dir.createFile(path.currentIo(), name, .{});
        defer file.close(path.currentIo());
        try file.writeStreamingAll(path.currentIo(), &self.bytes);
    }
};

test "runtime issue 172 detects same SONAME regression and repair" {
    const a = std.testing.allocator;
    const io = path.currentIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "usr/bin");
    try tmp.dir.createDirPath(io, "usr/lib");
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPath(io, &buf)];
    const app = Fixture.make(true);
    try app.write(tmp.dir, "usr/bin/daemon");
    const new = Fixture.make(false);
    try new.write(tmp.dir, "usr/lib/unrelated.so");
    // The old provider exports `common` instead of `extra`.
    var old = new;
    old.put(u32, 472, 21);
    for ([_]bool{ false, true, false }) |fixed| {
        const provider = if (fixed) new else old;
        try provider.write(tmp.dir, "usr/lib/libprobe.so.1");
        var report: Report = .init(a);
        defer report.deinit();
        try inspectGeneration(a, "/", root, &report);
        try std.testing.expectEqual(@as(usize, 1), report.checked);
        try std.testing.expectEqual(@as(usize, @intFromBool(!fixed)), report.diagnostics.items.len);
        if (!fixed) {
            const found = report.diagnostics.items[0];
            try std.testing.expectEqual(Diagnostic.Kind.missing_symbol, found.kind);
            try std.testing.expectEqualStrings("extra", found.symbol.?);
            try std.testing.expect(std.mem.endsWith(u8, found.entry, "/usr/bin/daemon"));
        }
    }
    // A library required by a DSO belongs to the same startup scope.
    // If it disappears we can no longer conclude that a name is absent.
    var bridge = app;
    const dependency = "libleaf.so.1\x00";
    @memcpy(bridge.bytes[385..][0..dependency.len], dependency);
    try bridge.write(tmp.dir, "usr/lib/libprobe.so.1");
    {
        var incomplete: Report = .init(a);
        defer incomplete.deinit();
        try inspectGeneration(a, "/", root, &incomplete);
        try std.testing.expectEqual(@as(usize, 1), incomplete.diagnostics.items.len);
        try std.testing.expectEqual(Diagnostic.Kind.incomplete, incomplete.diagnostics.items[0].kind);
        try std.testing.expectEqualStrings("libleaf.so.1", incomplete.diagnostics.items[0].library.?);
    }
    try new.write(tmp.dir, "usr/lib/libleaf.so.1");
    {
        var complete: Report = .init(a);
        defer complete.deinit();
        try inspectGeneration(a, "/", root, &complete);
        try std.testing.expectEqual(@as(usize, 0), complete.diagnostics.items.len);
    }
    try old.write(tmp.dir, "usr/lib/libprobe.so.1");
    var weak = app;
    weak.bytes[476] = 0x22;
    try weak.write(tmp.dir, "usr/bin/daemon");
    var report: Report = .init(a);
    defer report.deinit();
    try inspectGeneration(a, "/", root, &report);
    try std.testing.expectEqual(@as(usize, 0), report.diagnostics.items.len);
}

test "runtime reads /mere link targets from the selected root" {
    const a = std.testing.allocator;
    const io = path.currentIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPath(io, &buf)];
    // The generation links its files to /mere/store, as a profile does
    // under any root; the store is under the selected root, not at /mere.
    try tmp.dir.createDirPath(io, "mere/store/aaaa-probe/usr/bin");
    try tmp.dir.createDirPath(io, "mere/store/aaaa-probe/usr/lib");
    try Fixture.make(true).write(tmp.dir, "mere/store/aaaa-probe/usr/bin/daemon");
    var old = Fixture.make(false);
    old.put(u32, 472, 21);
    try old.write(tmp.dir, "mere/store/aaaa-probe/usr/lib/libprobe.so.1");
    try tmp.dir.createDirPath(io, "gen/usr/lib");
    try tmp.dir.symLink(io, "/mere/store/aaaa-probe/usr/lib/libprobe.so.1", "gen/usr/lib/libprobe.so.1", .{});
    // The only entry directory is itself a link into the store.
    try tmp.dir.symLink(io, "/mere/store/aaaa-probe/usr/bin", "gen/bin", .{});
    const generation = try join(a, &.{ root, "gen" });
    defer a.free(generation);

    var report: Report = .init(a);
    defer report.deinit();
    try inspectGeneration(a, root, generation, &report);
    try std.testing.expectEqual(@as(usize, 1), report.checked);
    try std.testing.expectEqual(@as(usize, 1), report.diagnostics.items.len);
    const found = report.diagnostics.items[0];
    try std.testing.expectEqual(Diagnostic.Kind.missing_symbol, found.kind);
    try std.testing.expect(std.mem.startsWith(u8, found.object.?, root));
}

test "runtime skips hidden versioned definitions, as musl's lookup does" {
    const a = std.testing.allocator;
    const io = path.currentIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "usr/bin");
    try tmp.dir.createDirPath(io, "usr/lib");
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPath(io, &buf)];
    try Fixture.make(true).write(tmp.dir, "usr/bin/daemon");
    for ([_]bool{ true, false }) |hidden| {
        // A .gnu.version in the otherwise unused section 0: `extra` at the
        // base version, hidden or not.
        var provider = Fixture.make(false);
        provider.section(0, @backingInt(std.elf.SHT.GNU_VERSYM), 600, 4, 2);
        provider.put(u16, 602, if (hidden) 0x8001 else 0x0001);
        try provider.write(tmp.dir, "usr/lib/libprobe.so.1");
        var report: Report = .init(a);
        defer report.deinit();
        try inspectGeneration(a, "/", root, &report);
        try std.testing.expectEqual(@as(usize, @intFromBool(hidden)), report.diagnostics.items.len);
        if (hidden) try std.testing.expectEqual(Diagnostic.Kind.missing_symbol, report.diagnostics.items[0].kind);
    }
}

test "runtime reports an entry directory it cannot list, and goes on" {
    const a = std.testing.allocator;
    const io = path.currentIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPath(io, &buf)];
    // `bin` is a file, so it cannot be listed; usr/bin still is.
    try tmp.dir.writeFile(io, .{ .sub_path = "bin", .data = "" });
    try tmp.dir.createDirPath(io, "usr/bin");
    try tmp.dir.createDirPath(io, "usr/lib");
    try Fixture.make(true).write(tmp.dir, "usr/bin/daemon");
    try Fixture.make(false).write(tmp.dir, "usr/lib/libprobe.so.1");
    var report: Report = .init(a);
    defer report.deinit();
    try inspectGeneration(a, "/", root, &report);
    try std.testing.expectEqual(@as(usize, 1), report.checked);
    try std.testing.expectEqual(@as(usize, 1), report.diagnostics.items.len);
    const found = report.diagnostics.items[0];
    try std.testing.expectEqual(Diagnostic.Kind.incomplete, found.kind);
    try std.testing.expect(std.mem.endsWith(u8, found.entry, "/bin"));
}

test "runtime search paths: bare $ORIGIN and empty components, as musl reads them" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const node = Node{ .real = "/store/app", .opened = "/store/bin/app", .object = .{ .machine = .X86_64, .runpath = "$ORIGIN::${ORIGIN}/../lib:" } };
    const dirs = try searchDirectories(a, "/gen", "/", node);
    try std.testing.expectEqual(@as(usize, 2), dirs.len);
    try std.testing.expectEqualStrings("/store/bin", dirs[0]);
    try std.testing.expectEqualStrings("/store/bin/../lib", dirs[1]);
    const odd = Node{ .real = "/a", .opened = "/a", .object = .{ .machine = .X86_64, .runpath = "$ORIGINAL/lib" } };
    try std.testing.expectError(error.UnsupportedSearchPath, searchDirectories(a, "/gen", "/", odd));
}

test "runtime takes the names musl reserves for itself to be libc" {
    try std.testing.expect(providedByLoader("libc.so"));
    try std.testing.expect(providedByLoader("libc.musl-x86_64.so.1"));
    try std.testing.expect(providedByLoader("libpthread.so.0"));
    try std.testing.expect(providedByLoader("libm.so.6"));
    try std.testing.expect(!providedByLoader("libcrypto.so.3"));
    try std.testing.expect(!providedByLoader("libmagic.so.1"));
    try std.testing.expect(!providedByLoader("libdbus-1.so.3"));

    // An executable needing libm.so.6 is checked against libc.so.
    const a = std.testing.allocator;
    const io = path.currentIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "usr/bin");
    try tmp.dir.createDirPath(io, "usr/lib");
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPath(io, &buf)];
    // The fixture's needed name "libprobe.so.1" becomes "libm.so.6".
    var app = Fixture.make(true);
    @memcpy(app.bytes[385..][0.."libm.so.6\x00".len], "libm.so.6\x00");
    try app.write(tmp.dir, "usr/bin/daemon");
    try Fixture.make(false).write(tmp.dir, "usr/lib/libc.so");
    var report: Report = .init(a);
    defer report.deinit();
    try inspectGeneration(a, "/", root, &report);
    try std.testing.expectEqual(@as(usize, 1), report.checked);
    try std.testing.expectEqual(@as(usize, 0), report.diagnostics.items.len);
}

test "runtime looks past a search directory that cannot hold the library" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = path.currentIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "file", .data = "" });
    try tmp.dir.createDirPath(io, "lib");
    try tmp.dir.writeFile(io, .{ .sub_path = "lib/libx.so.1", .data = "" });
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPath(io, &buf)];
    const dirs = [_][]const u8{ try join(a, &.{ root, "file" }), try join(a, &.{ root, "lib" }) };
    const found = (try locate(a, "/", &dirs, "libx.so.1")).?;
    try std.testing.expectEqualStrings(try join(a, &.{ root, "lib/libx.so.1" }), found.opened);
}

test "runtime checks data an executable copies from a library" {
    const a = std.testing.allocator;
    const io = path.currentIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "usr/bin");
    try tmp.dir.createDirPath(io, "usr/lib");
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPath(io, &buf)];
    // The consumer defines `extra` itself and fills it by R_X86_64_COPY.
    var app = Fixture.make(true);
    app.put(u16, 478, 1);
    app.put(u32, 536, @backingInt(std.elf.R_X86_64.COPY));
    try app.write(tmp.dir, "usr/bin/daemon");
    const new = Fixture.make(false);
    // The old provider exports `common` instead of `extra`.
    var old = new;
    old.put(u32, 472, 21);
    for ([_]bool{ false, true }) |fixed| {
        try (if (fixed) new else old).write(tmp.dir, "usr/lib/libprobe.so.1");
        var report: Report = .init(a);
        defer report.deinit();
        try inspectGeneration(a, "/", root, &report);
        try std.testing.expectEqual(@as(usize, 1), report.checked);
        try std.testing.expectEqual(@as(usize, if (fixed) 0 else 1), report.diagnostics.items.len);
        if (!fixed) {
            const found = report.diagnostics.items[0];
            try std.testing.expectEqual(Diagnostic.Kind.missing_symbol, found.kind);
            try std.testing.expectEqualStrings("extra", found.symbol.?);
        }
    }
}

test "runtime ignores the search path of a library that needs nothing" {
    const a = std.testing.allocator;
    const io = path.currentIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "usr/bin");
    try tmp.dir.createDirPath(io, "usr/lib");
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPath(io, &buf)];
    try Fixture.make(true).write(tmp.dir, "usr/bin/daemon");
    // The provider's .dynamic gains DT_RUNPATH "lib", a relative path.
    var provider = Fixture.make(false);
    provider.put(u64, 512, std.elf.DT_RUNPATH);
    provider.put(u64, 520, 11);
    provider.section(3, 6, 496, 48, 1);
    try provider.write(tmp.dir, "usr/lib/libprobe.so.1");
    var report: Report = .init(a);
    defer report.deinit();
    try inspectGeneration(a, "/", root, &report);
    try std.testing.expectEqual(@as(usize, 1), report.checked);
    try std.testing.expectEqual(@as(usize, 0), report.diagnostics.items.len);
}
