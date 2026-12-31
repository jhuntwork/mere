const std = @import("std");
const builtin = @import("builtin");
const kdl = @import("kdl.zig");
const kdl_layout = @import("kdl_layout.zig");
const errors = @import("errors.zig");
const path_mod = @import("path.zig");
const mere = @import("mere.zig");
const publish = @import("publish.zig");

const Std = errors.StandardErrors;
pub const GenerationError = Std.OutOfMemory || Std.FileSystem || Std.PermissionDenied || Std.InvalidInput || error{
    ParseError,
    InvalidManifest,
    GenerationNotFound,
    ProfilesNotFound,
    NoCurrentGeneration,
    NoPreviousGeneration,
    /// The manifest entry is a link, not a regular file, oversized, or
    /// changed while it was read: refused before or instead of parsing.
    UnsafeManifest,
};

pub const MANIFEST_SCHEMA_VERSION: u32 = 2;
pub const MANIFEST_FILENAME = "profile.kdl";
pub const REALIZATION_FILENAME = "realization.v1";
pub const GENERATION_PREFIX = "gen-";
pub const CURRENT_SYMLINK = "current";
const REALIZATION_MAGIC: *const [8]u8 = "MERERLZ1";
const REALIZATION_SCHEMA_VERSION: u32 = 1;
const REALIZATION_HEADER_SIZE: usize = 8 + 4 + 4;
const MAX_REALIZATION_FILE_SIZE: u64 = 128 * 1024 * 1024;

pub const PackageEntry = struct {
    name: []const u8,
    version: []const u8,
    release: u32,
    arch: []const u8,
    store_path: []const u8,
    content_hash: []const u8, // 64 hex chars
    requested: bool = true,
    constraint_expr: ?[]const u8 = null,

    pub fn deinit(self: *PackageEntry, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        allocator.free(self.version);
        allocator.free(self.arch);
        allocator.free(self.store_path);
        allocator.free(self.content_hash);
        if (self.constraint_expr) |constraint| allocator.free(constraint);
    }
};

/// A package specification from a user's profile.kdl input.
/// Follows the input resolution gradient: content-hash → version → name only.
pub const PackageSpec = struct {
    name: []const u8,
    version: ?[]const u8 = null,
    release: ?u32 = null,
    content_hash: ?[]const u8 = null,
    requested: bool = true,
    constraint_expr: ?[]const u8 = null,

    pub fn deinit(self: *PackageSpec, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        if (self.version) |v| allocator.free(v);
        if (self.content_hash) |h| allocator.free(h);
        if (self.constraint_expr) |constraint| allocator.free(constraint);
    }
};

pub const RealizationEntry = struct {
    path: []const u8,
    owner_package_index: u32,

    pub fn deinit(self: *RealizationEntry, allocator: std.mem.Allocator) void {
        allocator.free(self.path);
    }
};

pub const RealizationData = struct {
    entries: std.ArrayList(RealizationEntry),
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator) RealizationData {
        return .{
            .entries = .empty,
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *RealizationData) void {
        for (self.entries.items) |*entry| {
            entry.deinit(self.allocator);
        }
        self.entries.deinit(self.allocator);
    }

    pub fn addEntry(self: *RealizationData, path: []const u8, owner_package_index: u32) GenerationError!void {
        try validateRealizationPath(path);
        const path_copy = self.allocator.dupe(u8, path) catch return GenerationError.OutOfMemory;
        errdefer self.allocator.free(path_copy);
        self.entries.append(self.allocator, .{
            .path = path_copy,
            .owner_package_index = owner_package_index,
        }) catch return GenerationError.OutOfMemory;
    }

    pub fn canonicalize(self: *RealizationData) GenerationError!void {
        std.mem.sort(RealizationEntry, self.entries.items, {}, lessThanRealizationEntry);
        try self.validateCanonical();
    }

    pub fn validateCanonical(self: *const RealizationData) GenerationError!void {
        var prev: ?[]const u8 = null;
        for (self.entries.items) |entry| {
            try validateRealizationPath(entry.path);
            if (prev) |previous| {
                if (!std.mem.lessThan(u8, previous, entry.path)) return GenerationError.InvalidManifest;
            }
            prev = entry.path;
        }
    }

    pub fn encode(self: *const RealizationData, allocator: std.mem.Allocator) GenerationError![]u8 {
        try self.validateCanonical();

        var total_size: usize = REALIZATION_HEADER_SIZE;
        for (self.entries.items) |entry| {
            total_size = std.math.add(usize, total_size, 4) catch return GenerationError.OutOfMemory;
            total_size = std.math.add(usize, total_size, 4) catch return GenerationError.OutOfMemory;
            total_size = std.math.add(usize, total_size, entry.path.len) catch return GenerationError.OutOfMemory;
        }

        const buffer = allocator.alloc(u8, total_size) catch return GenerationError.OutOfMemory;
        errdefer allocator.free(buffer);

        var offset: usize = 0;
        @memcpy(buffer[offset..][0..8], REALIZATION_MAGIC);
        offset += 8;

        std.mem.writeInt(u32, buffer[offset..][0..4], REALIZATION_SCHEMA_VERSION, .little);
        offset += 4;

        const entry_count: u32 = @intCast(self.entries.items.len);
        std.mem.writeInt(u32, buffer[offset..][0..4], entry_count, .little);
        offset += 4;

        for (self.entries.items) |entry| {
            std.mem.writeInt(u32, buffer[offset..][0..4], entry.owner_package_index, .little);
            offset += 4;

            const path_len: u32 = @intCast(entry.path.len);
            std.mem.writeInt(u32, buffer[offset..][0..4], path_len, .little);
            offset += 4;

            @memcpy(buffer[offset..][0..entry.path.len], entry.path);
            offset += entry.path.len;
        }

        return buffer;
    }

    pub fn decode(allocator: std.mem.Allocator, input: []const u8) GenerationError!RealizationData {
        if (input.len < REALIZATION_HEADER_SIZE) return GenerationError.InvalidManifest;

        var offset: usize = 0;
        if (!std.mem.eql(u8, input[offset..][0..8], REALIZATION_MAGIC)) return GenerationError.InvalidManifest;
        offset += 8;

        const schema_version = std.mem.readInt(u32, input[offset..][0..4], .little);
        if (schema_version != REALIZATION_SCHEMA_VERSION) return GenerationError.InvalidManifest;
        offset += 4;

        const entry_count = std.mem.readInt(u32, input[offset..][0..4], .little);
        offset += 4;

        var data = RealizationData.init(allocator);
        errdefer data.deinit();

        try data.entries.ensureTotalCapacity(allocator, entry_count);

        var i: u32 = 0;
        while (i < entry_count) : (i += 1) {
            if (offset + 8 > input.len) return GenerationError.InvalidManifest;

            const owner_package_index = std.mem.readInt(u32, input[offset..][0..4], .little);
            offset += 4;

            const path_len = std.mem.readInt(u32, input[offset..][0..4], .little);
            offset += 4;
            if (offset + path_len > input.len) return GenerationError.InvalidManifest;

            const path_copy = allocator.dupe(u8, input[offset .. offset + path_len]) catch {
                return GenerationError.OutOfMemory;
            };
            data.entries.append(allocator, .{
                .path = path_copy,
                .owner_package_index = owner_package_index,
            }) catch {
                allocator.free(path_copy);
                return GenerationError.OutOfMemory;
            };
            offset += path_len;
        }

        if (offset != input.len) return GenerationError.InvalidManifest;
        try data.validateCanonical();
        return data;
    }
};

pub const GenerationManifest = struct {
    schema_version: u32,
    generation: ?u32,
    created_at: u64, // Unix epoch seconds
    packages: std.ArrayList(PackageEntry),

    // Optional fields
    parent_generation: ?u32,
    notes: ?[]const u8,
    selected_profile: ?[]const u8,
    tool_version: ?[]const u8,

    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator, generation_num: u32) GenerationManifest {
        return GenerationManifest{
            .schema_version = MANIFEST_SCHEMA_VERSION,
            .generation = generation_num,
            .created_at = @intCast(std.Io.Clock.real.now(path_mod.currentIo()).toSeconds()),
            .packages = .empty,
            .parent_generation = null,
            .notes = null,
            .selected_profile = null,
            .tool_version = null,
            .allocator = allocator,
        };
    }

    pub fn initRoot(allocator: std.mem.Allocator) GenerationManifest {
        return GenerationManifest{
            .schema_version = MANIFEST_SCHEMA_VERSION,
            .generation = null,
            .created_at = @intCast(std.Io.Clock.real.now(path_mod.currentIo()).toSeconds()),
            .packages = .empty,
            .parent_generation = null,
            .notes = null,
            .selected_profile = null,
            .tool_version = null,
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *GenerationManifest) void {
        for (self.packages.items) |*pkg| {
            pkg.deinit(self.allocator);
        }
        self.packages.deinit(self.allocator);

        if (self.notes) |n| self.allocator.free(n);
        if (self.selected_profile) |s| self.allocator.free(s);
        if (self.tool_version) |t| self.allocator.free(t);
    }

    pub fn addPackage(
        self: *GenerationManifest,
        name: []const u8,
        version: []const u8,
        release: u32,
        arch: []const u8,
        store_path: []const u8,
        content_hash: []const u8,
    ) GenerationError!void {
        return self.addPackageWithIntent(name, version, release, arch, store_path, content_hash, true, null);
    }

    pub fn addPackageWithIntent(
        self: *GenerationManifest,
        name: []const u8,
        version: []const u8,
        release: u32,
        arch: []const u8,
        store_path: []const u8,
        content_hash: []const u8,
        requested: bool,
        constraint_expr: ?[]const u8,
    ) GenerationError!void {
        const entry = PackageEntry{
            .name = self.allocator.dupe(u8, name) catch return GenerationError.OutOfMemory,
            .version = self.allocator.dupe(u8, version) catch return GenerationError.OutOfMemory,
            .release = release,
            .arch = self.allocator.dupe(u8, arch) catch return GenerationError.OutOfMemory,
            .store_path = self.allocator.dupe(u8, store_path) catch return GenerationError.OutOfMemory,
            .content_hash = self.allocator.dupe(u8, content_hash) catch return GenerationError.OutOfMemory,
            .requested = requested,
            .constraint_expr = if (constraint_expr) |constraint|
                self.allocator.dupe(u8, constraint) catch return GenerationError.OutOfMemory
            else
                null,
        };

        self.packages.append(self.allocator, entry) catch return GenerationError.OutOfMemory;
    }

    pub fn encode(self: *const GenerationManifest, allocator: std.mem.Allocator) GenerationError![]u8 {
        var buffer: std.ArrayList(u8) = .empty;
        errdefer buffer.deinit(allocator);

        const a = allocator;
        const append = struct {
            fn f(buf: *std.ArrayList(u8), alloc: std.mem.Allocator, s: []const u8) GenerationError!void {
                buf.appendSlice(alloc, s) catch return GenerationError.OutOfMemory;
            }
        }.f;

        try append(&buffer, a, "profile {\n");

        const sv = a.print("    schema-version {d}\n", .{self.schema_version}) catch return GenerationError.OutOfMemory;
        defer a.free(sv);
        try append(&buffer, a, sv);

        if (self.generation) |gen| {
            const line = a.print("    generation {d}\n", .{gen}) catch return GenerationError.OutOfMemory;
            defer a.free(line);
            try append(&buffer, a, line);
        }

        if (self.parent_generation) |parent| {
            const line = a.print("    parent-generation {d}\n", .{parent}) catch return GenerationError.OutOfMemory;
            defer a.free(line);
            try append(&buffer, a, line);
        }

        const ca = a.print("    created-at {d}\n", .{self.created_at}) catch return GenerationError.OutOfMemory;
        defer a.free(ca);
        try append(&buffer, a, ca);

        if (self.tool_version) |ver| {
            const line = a.print("    tool-version \"{s}\"\n", .{ver}) catch return GenerationError.OutOfMemory;
            defer a.free(line);
            try append(&buffer, a, line);
        }

        if (self.notes) |notes| {
            try append(&buffer, a, "    notes ");
            try appendKdlString(&buffer, a, notes);
            try append(&buffer, a, "\n");
        }

        if (self.selected_profile) |prof| {
            try append(&buffer, a, "    profile-name ");
            try appendKdlString(&buffer, a, prof);
            try append(&buffer, a, "\n");
        }

        try self.encodePackages(&buffer, a);

        try append(&buffer, a, "}\n");

        return buffer.toOwnedSlice(a) catch return GenerationError.OutOfMemory;
    }

    /// The form `mere profile lock` writes into a user's file: the schema
    /// version and the packages, without generation numbers, timestamps or
    /// names, so locking the same resolution twice gives identical bytes.
    pub fn encodeLock(self: *const GenerationManifest, allocator: std.mem.Allocator) GenerationError![]u8 {
        var buffer: std.ArrayList(u8) = .empty;
        errdefer buffer.deinit(allocator);
        const header = allocator.print("profile {{\n    schema-version {d}\n", .{self.schema_version}) catch return GenerationError.OutOfMemory;
        defer allocator.free(header);
        buffer.appendSlice(allocator, header) catch return GenerationError.OutOfMemory;
        try self.encodePackages(&buffer, allocator);
        buffer.appendSlice(allocator, "}\n") catch return GenerationError.OutOfMemory;
        return buffer.toOwnedSlice(allocator) catch return GenerationError.OutOfMemory;
    }

    fn encodePackages(self: *const GenerationManifest, buffer: *std.ArrayList(u8), a: std.mem.Allocator) GenerationError!void {
        const append = struct {
            fn f(buf: *std.ArrayList(u8), alloc: std.mem.Allocator, s: []const u8) GenerationError!void {
                buf.appendSlice(alloc, s) catch return GenerationError.OutOfMemory;
            }
        }.f;
        // Sort packages by name for canonical output
        const sorted = a.alloc(PackageEntry, self.packages.items.len) catch return GenerationError.OutOfMemory;
        defer a.free(sorted);
        @memcpy(sorted, self.packages.items);
        std.mem.sort(PackageEntry, sorted, {}, struct {
            fn lessThan(_: void, lhs: PackageEntry, rhs: PackageEntry) bool {
                return std.mem.lessThan(u8, lhs.name, rhs.name);
            }
        }.lessThan);

        for (sorted) |pkg| {
            try append(buffer, a, "    ");
            try encodePackageEntry(buffer, a, pkg);
            try append(buffer, a, "\n");
        }
    }

    /// Write the file at `original` with this resolution's state, changing
    /// only its package entries: each entry the resolution keeps is
    /// rewritten in place, entries it no longer needs are removed, and new
    /// ones are added at the end of the profile block. Comments, blank lines,
    /// order and other nodes stay as written. Returns null when the file's
    /// layout cannot be followed, so the caller can fall back to encodeLock.
    pub fn encodeLockInPlace(self: *const GenerationManifest, allocator: std.mem.Allocator, original: []const u8) GenerationError!?[]u8 {
        const specs = try parseProfilePackageSpecs(allocator, original);
        defer {
            for (specs) |*spec| spec.deinit(allocator);
            allocator.free(specs);
        }
        var layout = kdl_layout.scanProfile(allocator, original) catch |err| switch (err) {
            error.OutOfMemory => return GenerationError.OutOfMemory,
            error.Unsupported => return null,
        };
        defer layout.deinit(allocator);
        if (layout.packages.len != specs.len) return null;
        for (layout.packages, specs) |node, spec| {
            if (!firstArgNames(original, node, spec.name)) return null;
        }

        const used = allocator.alloc(bool, self.packages.items.len) catch return GenerationError.OutOfMemory;
        defer allocator.free(used);
        @memset(used, false);

        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        var cursor: usize = 0;
        for (layout.packages, specs) |node, spec| {
            // A package listed twice keeps its first entry, as the
            // canonical form would.
            var index = self.packageIndex(spec.name);
            if (index) |i| if (used[i]) {
                index = null;
            };
            const replaced: Span = if (index == null) wholeLine(original, node.span) else node.span;
            out.appendSlice(allocator, original[cursor..replaced.start]) catch return GenerationError.OutOfMemory;
            if (index) |i| {
                used[i] = true;
                try encodePackageEntry(&out, allocator, self.packages.items[i]);
            }
            cursor = replaced.end;
        }

        // New entries go on lines of their own before the closing brace,
        // indented like the file's first entry.
        const close = layout.close_brace;
        const close_line = lineStart(original, close);
        const brace_alone = isBlank(original[close_line..close]);
        const insert_at = if (brace_alone) close_line else close;
        out.appendSlice(allocator, original[cursor..insert_at]) catch return GenerationError.OutOfMemory;
        const indent = if (layout.packages.len > 0) lineIndent(original, layout.packages[0].span.start) else "    ";

        const added = allocator.alloc(PackageEntry, self.packages.items.len) catch return GenerationError.OutOfMemory;
        defer allocator.free(added);
        var count: usize = 0;
        for (self.packages.items, used) |pkg, was_used| {
            if (was_used) continue;
            added[count] = pkg;
            count += 1;
        }
        std.mem.sort(PackageEntry, added[0..count], {}, struct {
            fn lessThan(_: void, lhs: PackageEntry, rhs: PackageEntry) bool {
                return std.mem.lessThan(u8, lhs.name, rhs.name);
            }
        }.lessThan);
        // Added lines end the way the file's lines do.
        const newline: []const u8 = if (std.mem.indexOf(u8, original, "\r\n") != null) "\r\n" else "\n";
        if (count > 0 and !brace_alone) out.appendSlice(allocator, newline) catch return GenerationError.OutOfMemory;
        for (added[0..count]) |pkg| {
            out.appendSlice(allocator, indent) catch return GenerationError.OutOfMemory;
            try encodePackageEntry(&out, allocator, pkg);
            out.appendSlice(allocator, newline) catch return GenerationError.OutOfMemory;
        }
        out.appendSlice(allocator, original[insert_at..]) catch return GenerationError.OutOfMemory;
        return out.toOwnedSlice(allocator) catch return GenerationError.OutOfMemory;
    }

    fn packageIndex(self: *const GenerationManifest, name: []const u8) ?usize {
        for (self.packages.items, 0..) |pkg, i| {
            if (std.mem.eql(u8, pkg.name, name)) return i;
        }
        return null;
    }

    pub fn parse(allocator: std.mem.Allocator, store_root: []const u8, input: []const u8) GenerationError!GenerationManifest {
        var nodes = kdl.parseDocument(allocator, input) catch |err| {
            return switch (err) {
                kdl.KdlError.ParseError => GenerationError.ParseError,
                kdl.KdlError.OutOfMemory => GenerationError.OutOfMemory,
                else => GenerationError.InvalidManifest,
            };
        };
        defer {
            for (nodes.items) |*n| n.deinit();
            nodes.deinit(allocator);
        }

        // Find the "profile" node
        var profile_node: ?*const kdl.Node = null;
        for (nodes.items) |*node| {
            if (std.mem.eql(u8, node.name, "profile")) {
                profile_node = node;
                break;
            }
        }
        const root = profile_node orelse return GenerationError.InvalidManifest;

        const schema_version: u32 = blk: {
            const v = root.getChildInt("schema-version") orelse return GenerationError.InvalidManifest;
            if (v < 0 or v > std.math.maxInt(u32)) return GenerationError.InvalidManifest;
            break :blk @intCast(v);
        };
        if (schema_version != MANIFEST_SCHEMA_VERSION) return GenerationError.InvalidManifest;

        const created_at: u64 = blk: {
            const v = root.getChildInt("created-at") orelse return GenerationError.InvalidManifest;
            if (v < 0) return GenerationError.InvalidManifest;
            break :blk @intCast(v);
        };

        var manifest = GenerationManifest{
            .schema_version = schema_version,
            .generation = null,
            .created_at = created_at,
            .packages = .empty,
            .parent_generation = null,
            .notes = null,
            .selected_profile = null,
            .tool_version = null,
            .allocator = allocator,
        };
        errdefer manifest.deinit();

        if (root.getChildInt("generation")) |v| {
            if (v >= 0 and v <= std.math.maxInt(u32)) {
                manifest.generation = @intCast(v);
            }
        }

        if (root.getChildInt("parent-generation")) |v| {
            if (v >= 0 and v <= std.math.maxInt(u32)) {
                manifest.parent_generation = @intCast(v);
            }
        }

        if (root.getChildString("notes")) |s| {
            manifest.notes = allocator.dupe(u8, s) catch return GenerationError.OutOfMemory;
        }

        if (root.getChildString("profile-name")) |s| {
            manifest.selected_profile = allocator.dupe(u8, s) catch return GenerationError.OutOfMemory;
        }

        if (root.getChildString("tool-version")) |s| {
            manifest.tool_version = allocator.dupe(u8, s) catch return GenerationError.OutOfMemory;
        }

        for (root.children.items) |*child| {
            if (!std.mem.eql(u8, child.name, "package")) continue;

            const name = child.getFirstArgString() orelse return GenerationError.InvalidManifest;
            const version = child.getStringProperty("version") orelse return GenerationError.InvalidManifest;
            const release: u32 = blk: {
                const v = child.getIntProperty("release") orelse return GenerationError.InvalidManifest;
                if (v < 0 or v > std.math.maxInt(u32)) return GenerationError.InvalidManifest;
                break :blk @intCast(v);
            };
            const content_hash = child.getStringProperty("content-hash") orelse return GenerationError.InvalidManifest;
            const requested = if (child.getProperty("requested")) |value|
                value.getBoolean() orelse return GenerationError.InvalidManifest
            else
                true;
            const constraint_expr = child.getStringProperty("constraint");
            if (!requested and constraint_expr != null) return GenerationError.InvalidManifest;

            const store_dir_name = allocator.print("{s}-{s}-{s}", .{ content_hash, name, version }) catch return GenerationError.OutOfMemory;
            defer allocator.free(store_dir_name);
            const store_path = std.fs.path.join(allocator, &.{ store_root, store_dir_name }) catch return GenerationError.OutOfMemory;
            defer allocator.free(store_path);

            const host_arch = @tagName(builtin.target.cpu.arch);

            try manifest.addPackageWithIntent(name, version, release, host_arch, store_path, content_hash, requested, constraint_expr);
        }

        return manifest;
    }
};

const Span = kdl_layout.Span;

/// One package entry, without indentation or newline.
fn encodePackageEntry(buffer: *std.ArrayList(u8), a: std.mem.Allocator, pkg: PackageEntry) GenerationError!void {
    buffer.appendSlice(a, "package ") catch return GenerationError.OutOfMemory;
    try appendKdlString(buffer, a, pkg.name);
    buffer.appendSlice(a, " version=") catch return GenerationError.OutOfMemory;
    try appendKdlString(buffer, a, pkg.version);
    buffer.print(a, " release={d} content-hash=", .{pkg.release}) catch return GenerationError.OutOfMemory;
    try appendKdlString(buffer, a, pkg.content_hash);
    buffer.appendSlice(a, if (pkg.requested) " requested=#true" else " requested=#false") catch return GenerationError.OutOfMemory;
    if (pkg.constraint_expr) |constraint| {
        buffer.appendSlice(a, " constraint=") catch return GenerationError.OutOfMemory;
        try appendKdlString(buffer, a, constraint);
    }
}

/// Whether a scanned node's first argument is the name the parser read.
/// Names written as a bare identifier, a quoted string without escapes or
/// a KDL v2 raw string are compared; any other spelling is not decoded, so
/// it counts as a mismatch and the caller falls back.
fn firstArgNames(input: []const u8, node: kdl_layout.PackageNode, name: []const u8) bool {
    const arg = node.first_arg orelse return false;
    var text = input[arg.start..arg.end];
    if (text.len == 0) return false;
    if (text[0] == '#') {
        const hashes = std.mem.indexOfNone(u8, text, "#") orelse return false;
        if (text.len < 2 * hashes + 2) return false;
        text = text[hashes .. text.len - hashes];
        if (std.mem.startsWith(u8, text, "\"\"\"")) return false;
        return std.mem.eql(u8, text[1 .. text.len - 1], name);
    }
    if (text[0] != '"') return std.mem.eql(u8, text, name);
    if (text.len < 2 or std.mem.startsWith(u8, text, "\"\"\"") or std.mem.indexOfScalar(u8, text, '\\') != null) return false;
    return std.mem.eql(u8, text[1 .. text.len - 1], name);
}

fn lineStart(input: []const u8, offset: usize) usize {
    var i = offset;
    while (i > 0 and input[i - 1] != '\n' and input[i - 1] != '\r') i -= 1;
    return i;
}

fn lineIndent(input: []const u8, offset: usize) []const u8 {
    const start = lineStart(input, offset);
    return if (isBlank(input[start..offset])) input[start..offset] else "    ";
}

fn isBlank(text: []const u8) bool {
    for (text) |c| if (c != ' ' and c != '\t') return false;
    return true;
}

/// The span to delete to remove a node: its whole line, with a trailing
/// comment, when it is alone there; otherwise the node and the terminator
/// and spaces after it, so no stray `;` is left.
fn wholeLine(input: []const u8, span: Span) Span {
    var end = span.end;
    while (end < input.len and (input[end] == ' ' or input[end] == '\t' or input[end] == ';')) end += 1;
    const start = lineStart(input, span.start);
    if (!isBlank(input[start..span.start])) return .{ .start = span.start, .end = end };
    if (std.mem.startsWith(u8, input[end..], "//")) {
        while (end < input.len and input[end] != '\n' and input[end] != '\r') end += 1;
    }
    if (end < input.len and input[end] == '\r') end += 1;
    if (end < input.len and input[end] == '\n') {
        end += 1;
    } else if (end < input.len) {
        // Another node follows on the line: remove this one and its
        // terminator, keeping the indentation.
        return .{ .start = span.start, .end = end };
    }
    return .{ .start = start, .end = end };
}

/// Append `value` as a quoted KDL string, escaping what KDL requires so a
/// value can never end the string or add properties.
fn appendKdlString(buffer: *std.ArrayList(u8), a: std.mem.Allocator, value: []const u8) GenerationError!void {
    buffer.append(a, '"') catch return GenerationError.OutOfMemory;
    for (value) |c| {
        const escaped: ?[]const u8 = switch (c) {
            '"' => "\\\"",
            '\\' => "\\\\",
            '\n' => "\\n",
            '\r' => "\\r",
            '\t' => "\\t",
            else => null,
        };
        if (escaped) |e| {
            buffer.appendSlice(a, e) catch return GenerationError.OutOfMemory;
        } else if (c < 0x20 or c == 0x7f) {
            buffer.print(a, "\\u{{{x}}}", .{c}) catch return GenerationError.OutOfMemory;
        } else {
            buffer.append(a, c) catch return GenerationError.OutOfMemory;
        }
    }
    buffer.append(a, '"') catch return GenerationError.OutOfMemory;
}

/// Read a profile.kdl file from disk and return package specifications.
/// Returns owned PackageSpec slice — caller must deinit each spec and free the slice.
/// A failure is recorded in `ctx` with the file and the cause.
pub fn readProfilePackageSpecs(ctx: *mere.Context, file_path: []const u8) GenerationError![]PackageSpec {
    const allocator = ctx.allocator;
    const io = path_mod.currentIo();
    var file = path_mod.openExistingFile(file_path) catch |err| return failProfileFile(ctx, file_path, "opened", err);
    defer file.close(io);
    const stat = file.stat(io) catch |err| return failProfileFile(ctx, file_path, "read", err);
    if (stat.kind == .directory) return failProfileFile(ctx, file_path, "read", error.IsDir);
    const content = allocator.alloc(u8, @intCast(stat.size)) catch return GenerationError.OutOfMemory;
    defer allocator.free(content);
    const bytes_read = file.readPositionalAll(io, content, 0) catch |err| return failProfileFile(ctx, file_path, "read", err);
    if (bytes_read != stat.size) return ctx.fail(GenerationError.FileSystem, file_path, "the profile file changed while it was read");
    return parseProfilePackageSpecs(allocator, content) catch |err| switch (err) {
        error.OutOfMemory => err,
        else => ctx.fail(err, file_path, "the profile file is not a valid profile.kdl"),
    };
}

fn failProfileFile(ctx: *mere.Context, file_path: []const u8, comptime action: []const u8, err: anyerror) GenerationError {
    const to: GenerationError = switch (err) {
        error.AccessDenied, error.PermissionDenied => error.PermissionDenied,
        else => error.FileSystem,
    };
    return ctx.failFmt(to, file_path, "the profile file could not be " ++ action ++ ": {s}", .{@errorName(err)});
}

/// Parse package specifications from a profile.kdl file (minimal or full form).
/// Returns owned PackageSpec slice — caller must deinit each spec and free the slice.
pub fn parseProfilePackageSpecs(allocator: std.mem.Allocator, input: []const u8) GenerationError![]PackageSpec {
    var nodes = kdl.parseDocument(allocator, input) catch |err| {
        return switch (err) {
            kdl.KdlError.ParseError => GenerationError.ParseError,
            kdl.KdlError.OutOfMemory => GenerationError.OutOfMemory,
            else => GenerationError.InvalidManifest,
        };
    };
    defer {
        for (nodes.items) |*n| n.deinit();
        nodes.deinit(allocator);
    }

    // Find the "profile" node
    var profile_node: ?*const kdl.Node = null;
    for (nodes.items) |*node| {
        if (std.mem.eql(u8, node.name, "profile")) {
            profile_node = node;
            break;
        }
    }
    const root = profile_node orelse return GenerationError.InvalidManifest;

    var specs: std.ArrayList(PackageSpec) = .empty;
    errdefer {
        for (specs.items) |*s| s.deinit(allocator);
        specs.deinit(allocator);
    }

    for (root.children.items) |*child| {
        if (!std.mem.eql(u8, child.name, "package")) continue;
        const name = child.getFirstArgString() orelse return GenerationError.InvalidManifest;

        var spec = PackageSpec{
            .name = allocator.dupe(u8, name) catch return GenerationError.OutOfMemory,
        };
        errdefer spec.deinit(allocator);

        if (child.getStringProperty("version")) |v| {
            spec.version = allocator.dupe(u8, v) catch return GenerationError.OutOfMemory;
        }
        if (child.getIntProperty("release")) |r| {
            if (r >= 0 and r <= std.math.maxInt(u32)) {
                spec.release = @intCast(r);
            }
        }
        if (child.getStringProperty("content-hash")) |h| {
            spec.content_hash = allocator.dupe(u8, h) catch return GenerationError.OutOfMemory;
        }
        if (child.getProperty("requested")) |value| {
            spec.requested = value.getBoolean() orelse return GenerationError.InvalidManifest;
        }
        if (child.getStringProperty("constraint")) |constraint| {
            if (!spec.requested) return GenerationError.InvalidManifest;
            spec.constraint_expr = allocator.dupe(u8, constraint) catch return GenerationError.OutOfMemory;
        }

        specs.append(allocator, spec) catch return GenerationError.OutOfMemory;
    }

    return specs.toOwnedSlice(allocator) catch return GenerationError.OutOfMemory;
}

fn lessThanRealizationEntry(_: void, left: RealizationEntry, right: RealizationEntry) bool {
    return std.mem.lessThan(u8, left.path, right.path);
}

fn validateRealizationPath(path: []const u8) GenerationError!void {
    if (path.len == 0) return GenerationError.InvalidManifest;
    if (path[0] == '/' or path[path.len - 1] == '/') return GenerationError.InvalidManifest;

    var components = std.mem.tokenizeScalar(u8, path, '/');
    var count: usize = 0;
    while (components.next()) |component| {
        count += 1;
        if (component.len == 0) return GenerationError.InvalidManifest;
        if (std.mem.eql(u8, component, ".") or std.mem.eql(u8, component, "..")) {
            return GenerationError.InvalidManifest;
        }
    }
    if (count == 0) return GenerationError.InvalidManifest;
}

pub fn getNextGenerationNumber(ctx: *mere.Context, profile_dir: []const u8) GenerationError!u32 {
    var dir = std.Io.Dir.openDirAbsolute(path_mod.currentIo(), profile_dir, .{ .iterate = true }) catch |err| return switch (err) {
        error.FileNotFound => ctx.fail(GenerationError.ProfilesNotFound, profile_dir, "the profile does not exist"),
        else => readFailure(ctx, err, profile_dir, "open the profile"),
    };
    defer dir.close(path_mod.currentIo());

    var max_gen: u32 = 0;

    var iter = dir.iterate();
    while (iter.next(path_mod.currentIo()) catch |err| return readFailure(ctx, err, profile_dir, "list the generations")) |entry| {
        if (entry.kind != .directory) continue;
        if (parseGenerationNumber(entry.name)) |num| max_gen = @max(max_gen, num);
    }
    return max_gen + 1;
}

pub fn getGenerationPath(allocator: std.mem.Allocator, profile_dir: []const u8, generation: u32) error{OutOfMemory}![]const u8 {
    return allocator.print("{s}/" ++ GENERATION_PREFIX ++ "{d}", .{ profile_dir, generation });
}

pub fn getProfilePath(allocator: std.mem.Allocator, profiles_dir: []const u8, profile_name: []const u8) GenerationError![]const u8 {
    return std.fs.path.join(allocator, &.{ profiles_dir, profile_name }) catch {
        return GenerationError.OutOfMemory;
    };
}

/// The number of the generation directory `name`: exactly `gen-` followed by
/// decimal digits that fit a u32, written as mere writes them, without
/// leading zeros, so the path rebuilt from the number is the entry parsed.
/// `gen-3.staging`, `gen-+3`, `gen-03` and `gen-` are not generations.
pub fn parseGenerationNumber(name: []const u8) ?u32 {
    if (!std.mem.startsWith(u8, name, GENERATION_PREFIX)) return null;
    const digits = name[GENERATION_PREFIX.len..];
    if (digits.len == 0) return null;
    if (digits.len > 1 and digits[0] == '0') return null;
    var value: u32 = 0;
    for (digits) |c| {
        if (!std.ascii.isDigit(c)) return null;
        const times_ten = @mulWithOverflow(value, 10);
        if (times_ten[1] != 0) return null;
        const sum = @addWithOverflow(times_ten[0], c - '0');
        if (sum[1] != 0) return null;
        value = sum[0];
    }
    return value;
}

/// The GenerationError for a failed file operation on `subject`, recording
/// what was being done and why it failed.
fn readFailure(ctx: *mere.Context, err: anyerror, subject: []const u8, comptime doing: []const u8) GenerationError {
    const failure: GenerationError = switch (err) {
        error.OutOfMemory => return GenerationError.OutOfMemory,
        error.AccessDenied, error.PermissionDenied => GenerationError.PermissionDenied,
        else => GenerationError.FileSystem,
    };
    return ctx.failFmt(failure, subject, "failed to " ++ doing ++ " ({s})", .{@errorName(err)});
}

/// The generation `current` names, or null when there is no `current`.
pub fn getCurrentGeneration(ctx: *mere.Context, profile_dir: []const u8) GenerationError!?u32 {
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const current_path = std.mem.print(&path_buf, "{s}/{s}", .{ profile_dir, CURRENT_SYMLINK }) catch |err| switch (err) {
        error.NoSpaceLeft => return ctx.fail(GenerationError.InvalidInput, profile_dir, "the path of the profile is too long"),
    };

    var target_buf: [std.fs.max_path_bytes]u8 = undefined;
    const target_len = std.Io.Dir.readLinkAbsolute(path_mod.currentIo(), current_path, &target_buf) catch |err| return switch (err) {
        error.FileNotFound => null,
        else => readFailure(ctx, err, current_path, "read which generation is current"),
    };
    const target = target_buf[0..target_len];
    return parseGenerationNumber(target) orelse
        ctx.failFmt(GenerationError.InvalidInput, current_path, "it points to \"{s}\", which is not a generation", .{target});
}

/// The complete generations of a profile, ascending. Caller frees the slice
/// with the Context's allocator.
pub fn listGenerations(
    ctx: *mere.Context,
    store_root: []const u8,
    profile_dir: []const u8,
) GenerationError![]u32 {
    const allocator = ctx.allocator;
    var dir = std.Io.Dir.openDirAbsolute(path_mod.currentIo(), profile_dir, .{ .iterate = true }) catch |err| return switch (err) {
        error.FileNotFound => GenerationError.ProfilesNotFound,
        else => readFailure(ctx, err, profile_dir, "open the profile"),
    };
    defer dir.close(path_mod.currentIo());

    var generations: std.ArrayList(u32) = .empty;
    errdefer generations.deinit(allocator);

    var iter = dir.iterate();
    while (true) {
        const entry = iter.next(path_mod.currentIo()) catch |err| return readFailure(ctx, err, profile_dir, "list the generations");
        if (entry == null) break;
        const e = entry.?;

        if (e.kind != .directory) continue;

        if (parseGenerationNumber(e.name)) |num| {
            const gen_path = std.fs.path.join(allocator, &.{ profile_dir, e.name }) catch {
                return GenerationError.OutOfMemory;
            };
            defer allocator.free(gen_path);

            const prior_record = ctx.diagnostic_context;
            var manifest = readManifest(ctx, store_root, gen_path) catch |err| {
                switch (err) {
                    // Not a complete generation. Leaving it out is no failure.
                    GenerationError.GenerationNotFound,
                    GenerationError.InvalidManifest,
                    GenerationError.ParseError,
                    => {
                        ctx.diagnostic_context = prior_record;
                        continue;
                    },
                    else => return err,
                }
            };
            manifest.deinit();

            generations.append(allocator, num) catch {
                return GenerationError.OutOfMemory;
            };
        }
    }

    const items = generations.toOwnedSlice(allocator) catch {
        return GenerationError.OutOfMemory;
    };
    std.mem.sort(u32, items, {}, std.sort.asc(u32));

    return items;
}

pub fn findPreviousGeneration(
    ctx: *mere.Context,
    store_root: []const u8,
    profile_dir: []const u8,
) GenerationError!u32 {
    const current = try getCurrentGeneration(ctx, profile_dir) orelse {
        return GenerationError.NoCurrentGeneration;
    };

    const all_gens = try listGenerations(ctx, store_root, profile_dir);
    defer ctx.allocator.free(all_gens);

    var previous: ?u32 = null;
    for (all_gens) |gen| {
        if (gen < current) {
            if (previous == null or gen > previous.?) {
                previous = gen;
            }
        }
    }

    return previous orelse GenerationError.NoPreviousGeneration;
}

test "listGenerations ignores generation without profile.kdl" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const allocator = test_env.ctx.allocator;
    const profile_dir = try std.fs.path.join(allocator, &.{ test_env.path, "mere", "profiles", "system" });
    defer allocator.free(profile_dir);
    var profile_dir_handle = try path_mod.makePathAndOpenDir(profile_dir);
    profile_dir_handle.close(path_mod.currentIo());

    const gen1_path = try std.fs.path.join(allocator, &.{ profile_dir, "gen-1" });
    defer allocator.free(gen1_path);
    var gen1_dir = try path_mod.makePathAndOpenDir(gen1_path);
    gen1_dir.close(path_mod.currentIo());
    var manifest1 = GenerationManifest.init(allocator, 1);
    defer manifest1.deinit();
    try writeManifest(&test_env.ctx, gen1_path, &manifest1);

    const gen2_path = try std.fs.path.join(allocator, &.{ profile_dir, "gen-2" });
    defer allocator.free(gen2_path);
    var gen2_dir = try path_mod.makePathAndOpenDir(gen2_path);
    gen2_dir.close(path_mod.currentIo());

    const gen3_path = try std.fs.path.join(allocator, &.{ profile_dir, "gen-3" });
    defer allocator.free(gen3_path);
    var gen3_dir = try path_mod.makePathAndOpenDir(gen3_path);
    gen3_dir.close(path_mod.currentIo());
    var manifest3 = GenerationManifest.init(allocator, 3);
    defer manifest3.deinit();
    try writeManifest(&test_env.ctx, gen3_path, &manifest3);

    test_env.ctx.recordFailure(error.GenerationNotFound, "earlier", null);
    const gens = try listGenerations(&test_env.ctx, "/unused", profile_dir);
    defer allocator.free(gens);
    try mere.errors.expectExplained(&test_env.ctx, error.GenerationNotFound, .{ .subject = "earlier" });

    try std.testing.expectEqual(@as(usize, 2), gens.len);
    try std.testing.expectEqual(@as(u32, 1), gens[0]);
    try std.testing.expectEqual(@as(u32, 3), gens[1]);
}

test "listGenerations returns sorted list" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const allocator = test_env.ctx.allocator;
    const profile_dir = try std.fs.path.join(allocator, &.{ test_env.path, "mere", "profiles", "system" });
    defer allocator.free(profile_dir);
    var profile_dir_handle = try path_mod.makePathAndOpenDir(profile_dir);
    profile_dir_handle.close(path_mod.currentIo());

    for ([_]u32{ 3, 1, 5, 2 }) |n| {
        const gen_path = try allocator.print("{s}/gen-{d}", .{ profile_dir, n });
        defer allocator.free(gen_path);
        var gen_dir = try path_mod.makePathAndOpenDir(gen_path);
        gen_dir.close(path_mod.currentIo());

        var manifest = GenerationManifest.init(allocator, n);
        defer manifest.deinit();
        try writeManifest(&test_env.ctx, gen_path, &manifest);
    }

    const gens = try listGenerations(&test_env.ctx, "/unused", profile_dir);
    defer allocator.free(gens);

    try std.testing.expectEqual(@as(usize, 4), gens.len);
    try std.testing.expectEqual(@as(u32, 1), gens[0]);
    try std.testing.expectEqual(@as(u32, 2), gens[1]);
    try std.testing.expectEqual(@as(u32, 3), gens[2]);
    try std.testing.expectEqual(@as(u32, 5), gens[3]);
}

test "getCurrentGeneration returns null when no active generation" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const allocator = test_env.ctx.allocator;
    const profile_dir = try std.fs.path.join(allocator, &.{ test_env.path, "mere", "profiles", "system" });
    defer allocator.free(profile_dir);
    var profile_dir_handle = try path_mod.makePathAndOpenDir(profile_dir);
    profile_dir_handle.close(path_mod.currentIo());

    const current = try getCurrentGeneration(&test_env.ctx, profile_dir);
    try std.testing.expectEqual(@as(?u32, null), current);
}

test "getCurrentGeneration rejects malformed active generation target" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const allocator = test_env.ctx.allocator;
    const profile_dir = try std.fs.path.join(allocator, &.{ test_env.path, "mere", "profiles", "system" });
    defer allocator.free(profile_dir);
    var profile_dir_handle = try path_mod.makePathAndOpenDir(profile_dir);
    defer profile_dir_handle.close(path_mod.currentIo());
    try profile_dir_handle.symLink(path_mod.currentIo(), "not-a-generation", CURRENT_SYMLINK, .{});

    try std.testing.expectError(GenerationError.InvalidInput, getCurrentGeneration(&test_env.ctx, profile_dir));
}

test "findPreviousGeneration returns previous generation" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const allocator = test_env.ctx.allocator;
    const profile_dir = try std.fs.path.join(allocator, &.{ test_env.path, "mere", "profiles", "system" });
    defer allocator.free(profile_dir);
    var profile_dir_handle = try path_mod.makePathAndOpenDir(profile_dir);
    profile_dir_handle.close(path_mod.currentIo());

    for ([_]u32{ 1, 2, 3 }) |n| {
        const gen_path = try allocator.print("{s}/gen-{d}", .{ profile_dir, n });
        defer allocator.free(gen_path);
        var gen_dir = try path_mod.makePathAndOpenDir(gen_path);
        gen_dir.close(path_mod.currentIo());

        var manifest = GenerationManifest.init(allocator, n);
        defer manifest.deinit();
        try writeManifest(&test_env.ctx, gen_path, &manifest);
    }

    var current_handle = try std.Io.Dir.openDirAbsolute(path_mod.currentIo(), profile_dir, .{});
    defer current_handle.close(path_mod.currentIo());
    current_handle.deleteFile(path_mod.currentIo(), CURRENT_SYMLINK) catch {};
    try current_handle.symLink(path_mod.currentIo(), "gen-3", CURRENT_SYMLINK, .{});

    const previous = try findPreviousGeneration(&test_env.ctx, "/unused", profile_dir);
    try std.testing.expectEqual(@as(u32, 2), previous);
}

test "findPreviousGeneration fails when no previous generation" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const allocator = test_env.ctx.allocator;
    const profile_dir = try std.fs.path.join(allocator, &.{ test_env.path, "mere", "profiles", "system" });
    defer allocator.free(profile_dir);
    var profile_dir_handle = try path_mod.makePathAndOpenDir(profile_dir);
    profile_dir_handle.close(path_mod.currentIo());

    const gen_path = try std.fs.path.join(allocator, &.{ profile_dir, "gen-1" });
    defer allocator.free(gen_path);
    var gen_dir = try path_mod.makePathAndOpenDir(gen_path);
    gen_dir.close(path_mod.currentIo());

    var manifest = GenerationManifest.init(allocator, 1);
    defer manifest.deinit();
    try writeManifest(&test_env.ctx, gen_path, &manifest);

    var current_handle = try std.Io.Dir.openDirAbsolute(path_mod.currentIo(), profile_dir, .{});
    defer current_handle.close(path_mod.currentIo());
    current_handle.deleteFile(path_mod.currentIo(), CURRENT_SYMLINK) catch {};
    try current_handle.symLink(path_mod.currentIo(), "gen-1", CURRENT_SYMLINK, .{});

    const result = findPreviousGeneration(&test_env.ctx, "/unused", profile_dir);
    try std.testing.expectError(GenerationError.NoPreviousGeneration, result);
}

test "findPreviousGeneration fails when no current generation" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const allocator = test_env.ctx.allocator;
    const profile_dir = try std.fs.path.join(allocator, &.{ test_env.path, "mere", "profiles", "system" });
    defer allocator.free(profile_dir);
    var profile_dir_handle = try path_mod.makePathAndOpenDir(profile_dir);
    profile_dir_handle.close(path_mod.currentIo());

    const result = findPreviousGeneration(&test_env.ctx, "/unused", profile_dir);
    try std.testing.expectError(GenerationError.NoCurrentGeneration, result);
}

pub fn formatGenerationName(allocator: std.mem.Allocator, generation: u32) GenerationError![]const u8 {
    return allocator.print(GENERATION_PREFIX ++ "{d}", .{generation}) catch {
        return GenerationError.OutOfMemory;
    };
}

/// Read the manifest of the generation at `generation_dir`.
pub fn readManifest(ctx: *mere.Context, store_root: []const u8, generation_dir: []const u8) GenerationError!GenerationManifest {
    const allocator = ctx.allocator;
    const manifest_path = std.fs.path.join(allocator, &.{ generation_dir, MANIFEST_FILENAME }) catch {
        return GenerationError.OutOfMemory;
    };
    defer allocator.free(manifest_path);

    var file = path_mod.openExistingFile(manifest_path) catch |err| return switch (err) {
        error.FileNotFound => ctx.failFmt(GenerationError.GenerationNotFound, manifest_path, "failed to open the generation manifest ({s})", .{@errorName(err)}),
        else => readFailure(ctx, err, manifest_path, "open the generation manifest"),
    };
    defer file.close(path_mod.currentIo());
    return readManifestFile(ctx, store_root, file, manifest_path);
}

/// Read the manifest of the generation open as `generation_dir`, relative to
/// it: a link named `profile.kdl` is not followed, and anything but a
/// regular file of at most 16 MiB is refused as UnsafeManifest before it is
/// opened for reading, so nothing can block or have side effects. For a
/// directory that another user may write (§15.3.1). `generation_path` only
/// names it in records.
pub fn readManifestAt(ctx: *mere.Context, store_root: []const u8, generation_dir: std.Io.Dir, generation_path: []const u8) GenerationError!GenerationManifest {
    const linux = std.os.linux;
    const manifest_path = std.fs.path.join(ctx.allocator, &.{ generation_path, MANIFEST_FILENAME }) catch {
        return GenerationError.OutOfMemory;
    };
    defer ctx.allocator.free(manifest_path);

    // An O_PATH open has no effect on what it opens, whatever its type: a
    // FIFO, socket or device is refused by type before it is opened for
    // reading.
    const path_rc = linux.openat(generation_dir.handle, MANIFEST_FILENAME, .{ .PATH = true, .NOFOLLOW = true, .CLOEXEC = true }, 0);
    switch (linux.errno(path_rc)) {
        .SUCCESS => {},
        .NOENT => return ctx.fail(GenerationError.GenerationNotFound, manifest_path, "there is no generation manifest"),
        else => |errno| return errnoFailure(ctx, errno, manifest_path, "open the generation manifest"),
    }
    const path_fd: linux.fd_t = @intCast(path_rc);
    defer _ = linux.close(path_fd);
    const expected = try statFd(ctx, path_fd, manifest_path);
    if (expected.mode & linux.S.IFMT != linux.S.IFREG) return unsafeManifest(ctx, manifest_path);

    const rc = linux.openat(generation_dir.handle, MANIFEST_FILENAME, .{
        .ACCMODE = .RDONLY,
        .NOFOLLOW = true,
        .NONBLOCK = true,
        .CLOEXEC = true,
        .NOCTTY = true,
    }, 0);
    switch (linux.errno(rc)) {
        .SUCCESS => {},
        // Replaced since the first open.
        .NOENT, .LOOP, .NXIO => return unsafeManifest(ctx, manifest_path),
        else => |errno| return errnoFailure(ctx, errno, manifest_path, "open the generation manifest"),
    }
    const io = path_mod.currentIo();
    var file: std.Io.File = .{ .handle = @intCast(rc), .flags = .{ .nonblocking = true } };
    defer file.close(io);
    const opened = try statFd(ctx, file.handle, manifest_path);
    if (opened.dev_major != expected.dev_major or opened.dev_minor != expected.dev_minor or opened.ino != expected.ino) {
        return unsafeManifest(ctx, manifest_path);
    }
    return readManifestFile(ctx, store_root, file, manifest_path);
}

/// `readFailure` for a failed system call.
fn errnoFailure(ctx: *mere.Context, errno: std.os.linux.E, subject: []const u8, comptime doing: []const u8) GenerationError {
    return switch (errno) {
        .NOMEM => GenerationError.OutOfMemory,
        .ACCES => readFailure(ctx, error.AccessDenied, subject, doing),
        .PERM => readFailure(ctx, error.PermissionDenied, subject, doing),
        else => ctx.failFmt(GenerationError.FileSystem, subject, "failed to " ++ doing ++ " ({s})", .{errors.errnoName(errno)}),
    };
}

fn unsafeManifest(ctx: *mere.Context, manifest_path: []const u8) GenerationError {
    return ctx.fail(GenerationError.UnsafeManifest, manifest_path, "the generation manifest is not a regular file of a safe size, or changed while it was read");
}

fn statFd(ctx: *mere.Context, fd: std.os.linux.fd_t, manifest_path: []const u8) GenerationError!std.os.linux.Statx {
    const linux = std.os.linux;
    var stx: linux.Statx = undefined;
    const flags: u32 = linux.AT.EMPTY_PATH | linux.AT.SYMLINK_NOFOLLOW;
    switch (linux.errno(linux.statx(fd, "", @bitCast(flags), .{ .TYPE = true, .INO = true }, &stx))) {
        .SUCCESS => {},
        else => |errno| return errnoFailure(ctx, errno, manifest_path, "inspect the generation manifest"),
    }
    if (!stx.mask.TYPE or !stx.mask.INO) return ctx.fail(GenerationError.FileSystem, manifest_path, "the file system does not say what kind of file the generation manifest is");
    return stx;
}

const max_manifest_bytes = 16 * 1024 * 1024;

/// Read and parse the manifest open as `file`; `manifest_path` only names it
/// in records.
fn readManifestFile(ctx: *mere.Context, store_root: []const u8, file: std.Io.File, manifest_path: []const u8) GenerationError!GenerationManifest {
    const allocator = ctx.allocator;
    const io = path_mod.currentIo();
    const stat = file.stat(io) catch |err| return readFailure(ctx, err, manifest_path, "inspect the generation manifest");
    // A manifest lists packages; anything this large is not one, and
    // reading it whole would let whoever wrote it exhaust memory.
    if (stat.kind != .file or stat.size > max_manifest_bytes) return unsafeManifest(ctx, manifest_path);
    if (stat.size == 0) return ctx.fail(GenerationError.InvalidManifest, manifest_path, "the generation manifest is empty");

    const buffer = allocator.alloc(u8, @intCast(stat.size)) catch {
        return GenerationError.OutOfMemory;
    };
    defer allocator.free(buffer);

    const bytes_read = file.readPositionalAll(io, buffer, 0) catch |err| return readFailure(ctx, err, manifest_path, "read the generation manifest");
    // The file changed size while it was read.
    if (bytes_read != stat.size) return unsafeManifest(ctx, manifest_path);

    return GenerationManifest.parse(allocator, store_root, buffer) catch |err| switch (err) {
        error.OutOfMemory => err,
        else => ctx.failFmt(err, manifest_path, "the generation manifest is not valid ({s})", .{@errorName(err)}),
    };
}

fn mapPublicationError(err: publish.Error) GenerationError {
    return switch (err) {
        error.OutOfMemory => GenerationError.OutOfMemory,
        error.AccessDenied => GenerationError.PermissionDenied,
        else => GenerationError.FileSystem,
    };
}

fn writeMetadataFileAtomically(ctx: *mere.Context, destination: []const u8, content: []const u8) GenerationError!void {
    var parent = publish.openParent(destination) catch |err| return mapPublicationError(err);
    defer parent.close();
    _ = publish.replaceFile(ctx, parent.dir, parent.name, content, .{ .guarantee = .durable }) catch |err| return mapPublicationError(err);
}

test "readManifestAt refuses a link, FIFO, socket or oversized file without following or blocking" {
    var ctx = mere.Context.init(std.testing.allocator, "/");
    defer ctx.deinit();
    const linux = std.os.linux;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = path_mod.currentIo();
    try tmp.dir.createDirPath(io, "link");
    try tmp.dir.createDirPath(io, "fifo");
    try tmp.dir.writeFile(io, .{ .sub_path = "real.kdl", .data = "profile {}" });
    try tmp.dir.symLink(io, "../real.kdl", "link/" ++ MANIFEST_FILENAME, .{});
    var fifo_dir = try tmp.dir.openDir(io, "fifo", .{});
    defer fifo_dir.close(io);
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.mknodat(fifo_dir.handle, MANIFEST_FILENAME, linux.S.IFIFO | 0o600, 0)));
    var link_dir = try tmp.dir.openDir(io, "link", .{});
    defer link_dir.close(io);

    try std.testing.expectError(GenerationError.UnsafeManifest, readManifestAt(&ctx, "/mere/store", link_dir, "/link"));
    try std.testing.expectError(GenerationError.UnsafeManifest, readManifestAt(&ctx, "/mere/store", fifo_dir, "/fifo"));

    // A socket fails an O_RDONLY open with ENXIO; it is refused by type.
    try tmp.dir.createDirPath(io, "socket");
    var socket_dir = try tmp.dir.openDir(io, "socket", .{});
    defer socket_dir.close(io);
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.mknodat(socket_dir.handle, MANIFEST_FILENAME, linux.S.IFSOCK | 0o600, 0)));
    try std.testing.expectError(GenerationError.UnsafeManifest, readManifestAt(&ctx, "/mere/store", socket_dir, "/socket"));

    // An oversized regular file is refused before anything is allocated.
    try tmp.dir.createDirPath(io, "big");
    var big_dir = try tmp.dir.openDir(io, "big", .{});
    defer big_dir.close(io);
    var big = try big_dir.createFile(io, MANIFEST_FILENAME, .{});
    defer big.close(io);
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.ftruncate(big.handle, max_manifest_bytes + 1)));
    try std.testing.expectError(GenerationError.UnsafeManifest, readManifestAt(&ctx, "/mere/store", big_dir, "/big"));
}

test "generation metadata publication failures preserve visibility and map sync errors" {
    const faults = @import("fault_injection.zig");
    defer faults.clearForTest();
    var ctx = mere.Context.init(std.testing.allocator, "/");
    defer ctx.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(path_mod.currentIo(), &buffer);
    const destination = try std.fs.path.join(std.testing.allocator, &.{ buffer[0..len], "metadata" });
    defer std.testing.allocator.free(destination);
    try writeMetadataFileAtomically(&ctx, destination, "old");

    faults.setForTest(.publish_file_before_rename, .fail);
    try std.testing.expectError(GenerationError.FileSystem, writeMetadataFileAtomically(&ctx, destination, "before"));
    const old = try tmp.dir.readFileAlloc(path_mod.currentIo(), "metadata", std.testing.allocator, .limited(32));
    defer std.testing.allocator.free(old);
    try std.testing.expectEqualStrings("old", old);

    faults.setForTest(.publish_file_after_rename, .fail);
    try std.testing.expectError(GenerationError.FileSystem, writeMetadataFileAtomically(&ctx, destination, "after"));
    const after = try tmp.dir.readFileAlloc(path_mod.currentIo(), "metadata", std.testing.allocator, .limited(32));
    defer std.testing.allocator.free(after);
    try std.testing.expectEqualStrings("after", after);

    publish.failNextDirectorySyncForTest();
    try std.testing.expectError(GenerationError.FileSystem, writeMetadataFileAtomically(&ctx, destination, "synced-file"));
    const visible = try tmp.dir.readFileAlloc(path_mod.currentIo(), "metadata", std.testing.allocator, .limited(32));
    defer std.testing.allocator.free(visible);
    try std.testing.expectEqualStrings("synced-file", visible);
}

/// Write a generation manifest atomically. The public operation acquires the
/// process-wide store lock before publishing generation metadata.
pub fn writeManifest(ctx: *mere.Context, generation_dir: []const u8, manifest: *const GenerationManifest) GenerationError!void {
    try ctx.acquireStoreLockForMutation();
    defer ctx.releaseStoreLock();
    return writeManifestLocked(ctx, generation_dir, manifest);
}

fn writeManifestLocked(ctx: *mere.Context, generation_dir: []const u8, manifest: *const GenerationManifest) GenerationError!void {
    const allocator = ctx.allocator;
    const manifest_path = std.fs.path.join(allocator, &.{ generation_dir, MANIFEST_FILENAME }) catch {
        return GenerationError.OutOfMemory;
    };
    defer allocator.free(manifest_path);

    const content = try manifest.encode(allocator);
    defer allocator.free(content);

    try writeMetadataFileAtomically(ctx, manifest_path, content);
}

pub fn readRealization(allocator: std.mem.Allocator, generation_dir: []const u8) GenerationError!RealizationData {
    const realization_path = std.fs.path.join(allocator, &.{ generation_dir, REALIZATION_FILENAME }) catch {
        return GenerationError.OutOfMemory;
    };
    defer allocator.free(realization_path);

    const io = path_mod.currentIo();
    var file = path_mod.openExistingFile(realization_path) catch |err| {
        return switch (err) {
            error.FileNotFound => GenerationError.GenerationNotFound,
            error.AccessDenied => GenerationError.PermissionDenied,
            else => GenerationError.FileSystem,
        };
    };
    defer file.close(io);

    const stat = file.stat(io) catch |err| {
        return switch (err) {
            error.AccessDenied => GenerationError.PermissionDenied,
            else => GenerationError.FileSystem,
        };
    };

    if (stat.size > MAX_REALIZATION_FILE_SIZE) return GenerationError.InvalidManifest;

    const buffer = allocator.alloc(u8, @intCast(stat.size)) catch {
        return GenerationError.OutOfMemory;
    };
    defer allocator.free(buffer);

    const bytes_read = file.readPositionalAll(io, buffer, 0) catch |err| {
        return switch (err) {
            error.AccessDenied => GenerationError.PermissionDenied,
            else => GenerationError.FileSystem,
        };
    };
    if (bytes_read != @as(usize, @intCast(stat.size))) return GenerationError.FileSystem;

    return RealizationData.decode(allocator, buffer);
}

/// Write realization metadata atomically. The public operation acquires the
/// process-wide store lock before publishing generation metadata.
pub fn writeRealization(
    ctx: *mere.Context,
    generation_dir: []const u8,
    realization: *const RealizationData,
) GenerationError!void {
    try ctx.acquireStoreLockForMutation();
    defer ctx.releaseStoreLock();
    return writeRealizationLocked(ctx, generation_dir, realization);
}

fn writeRealizationLocked(
    ctx: *mere.Context,
    generation_dir: []const u8,
    realization: *const RealizationData,
) GenerationError!void {
    const allocator = ctx.allocator;
    const realization_path = std.fs.path.join(allocator, &.{ generation_dir, REALIZATION_FILENAME }) catch {
        return GenerationError.OutOfMemory;
    };
    defer allocator.free(realization_path);

    const content = try realization.encode(allocator);
    defer allocator.free(content);

    try writeMetadataFileAtomically(ctx, realization_path, content);
}

// Tests

test "GenerationManifest encode and parse roundtrip" {
    const allocator = std.testing.allocator;

    var manifest = GenerationManifest.init(allocator, 42);
    defer manifest.deinit();

    manifest.parent_generation = 41;
    manifest.notes = try allocator.dupe(u8, "test generation");
    manifest.tool_version = try allocator.dupe(u8, "test-version");

    try manifest.addPackageWithIntent(
        "nginx",
        "1.24.0",
        1,
        "x86_64",
        "/mere/store/abc123-nginx-1.24.0/",
        "abc123def456789012345678901234567890123456789012345678901234",
        true,
        ">=1.24 <2",
    );

    try manifest.addPackageWithIntent(
        "musl",
        "1.2.4",
        1,
        "x86_64",
        "/mere/store/def456-musl-1.2.4/",
        "def456abc123789012345678901234567890123456789012345678901234",
        false,
        null,
    );

    const encoded = try manifest.encode(allocator);
    defer allocator.free(encoded);

    var parsed = try GenerationManifest.parse(allocator, "/mere/store", encoded);
    defer parsed.deinit();

    try std.testing.expectEqual(@as(u32, 2), parsed.schema_version);
    try std.testing.expectEqual(@as(?u32, 42), parsed.generation);
    try std.testing.expectEqual(@as(?u32, 41), parsed.parent_generation);
    try std.testing.expectEqualStrings("test generation", parsed.notes.?);
    try std.testing.expectEqualStrings("test-version", parsed.tool_version.?);
    try std.testing.expectEqual(@as(usize, 2), parsed.packages.items.len);

    // Packages should be sorted by name in encoded output
    try std.testing.expectEqualStrings("musl", parsed.packages.items[0].name);
    try std.testing.expectEqualStrings("1.2.4", parsed.packages.items[0].version);
    try std.testing.expectEqual(@as(u32, 1), parsed.packages.items[0].release);
    try std.testing.expect(!parsed.packages.items[0].requested);
    try std.testing.expect(parsed.packages.items[0].constraint_expr == null);
    // Verify store path is derived from content-hash + name + version
    try std.testing.expectEqualStrings(
        "/mere/store/def456abc123789012345678901234567890123456789012345678901234-musl-1.2.4",
        parsed.packages.items[0].store_path,
    );
    try std.testing.expectEqualStrings("nginx", parsed.packages.items[1].name);
    try std.testing.expectEqualStrings("1.24.0", parsed.packages.items[1].version);
    try std.testing.expect(parsed.packages.items[1].requested);
    try std.testing.expectEqualStrings(">=1.24 <2", parsed.packages.items[1].constraint_expr.?);
}

test "legacy profile packages default to requested roots" {
    const allocator = std.testing.allocator;
    const input =
        \\profile {
        \\    schema-version 2
        \\    created-at 1234567890
        \\    package "demo" version="1.0.0" release=1 content-hash="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
        \\}
    ;

    var parsed = try GenerationManifest.parse(allocator, "/mere/store", input);
    defer parsed.deinit();

    try std.testing.expectEqual(@as(usize, 1), parsed.packages.items.len);
    try std.testing.expect(parsed.packages.items[0].requested);
    try std.testing.expect(parsed.packages.items[0].constraint_expr == null);
}

test "profile package specs preserve intent" {
    const allocator = std.testing.allocator;
    const input =
        \\profile {
        \\    package "app" version="2.0.0" release=3 content-hash="bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb" requested=#true constraint=">=2 <3"
        \\    package "lib" version="1.0.0" release=1 content-hash="cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc" requested=#false
        \\}
    ;

    const specs = try parseProfilePackageSpecs(allocator, input);
    defer {
        for (specs) |*spec| spec.deinit(allocator);
        allocator.free(specs);
    }

    try std.testing.expectEqual(@as(usize, 2), specs.len);
    try std.testing.expect(specs[0].requested);
    try std.testing.expectEqualStrings(">=2 <3", specs[0].constraint_expr.?);
    try std.testing.expect(!specs[1].requested);
    try std.testing.expect(specs[1].constraint_expr == null);
}

test "RealizationData encode and decode roundtrip" {
    const allocator = std.testing.allocator;

    var realization = RealizationData.init(allocator);
    defer realization.deinit();

    try realization.addEntry("usr/bin/tool", 1);
    try realization.addEntry("etc-defaults/myapp/config.conf", 0);
    try realization.canonicalize();

    const encoded = try realization.encode(allocator);
    defer allocator.free(encoded);

    var decoded = try RealizationData.decode(allocator, encoded);
    defer decoded.deinit();

    try std.testing.expectEqual(@as(usize, 2), decoded.entries.items.len);
    try std.testing.expectEqualStrings("etc-defaults/myapp/config.conf", decoded.entries.items[0].path);
    try std.testing.expectEqual(@as(u32, 0), decoded.entries.items[0].owner_package_index);
    try std.testing.expectEqualStrings("usr/bin/tool", decoded.entries.items[1].path);
    try std.testing.expectEqual(@as(u32, 1), decoded.entries.items[1].owner_package_index);
}

test "GenerationManifest parse rejects wrong schema version" {
    const allocator = std.testing.allocator;

    const input =
        \\profile {
        \\    schema-version 99
        \\    created-at 1234567890
        \\}
    ;

    const result = GenerationManifest.parse(allocator, "/unused", input);
    try std.testing.expectError(GenerationError.InvalidManifest, result);
}

test "GenerationManifest parse accepts named profile root manifest without generation" {
    const allocator = std.testing.allocator;

    const input =
        \\profile {
        \\    schema-version 2
        \\    created-at 1234567890
        \\}
    ;
    var parsed = try GenerationManifest.parse(allocator, "/unused", input);
    defer parsed.deinit();
    try std.testing.expectEqual(@as(?u32, null), parsed.generation);
}

test "GenerationManifest parse rejects missing required fields" {
    const allocator = std.testing.allocator;

    // Missing created-at
    const input =
        \\profile {
        \\    schema-version 2
        \\}
    ;
    try std.testing.expectError(GenerationError.InvalidManifest, GenerationManifest.parse(allocator, "/unused", input));
}

test "GenerationManifest parse rejects negative integers" {
    const allocator = std.testing.allocator;

    const input =
        \\profile {
        \\    schema-version 2
        \\    generation -1
        \\    created-at 1234567890
        \\}
    ;

    // Negative generation is silently ignored (not in u32 range), so it parses as null
    var parsed = try GenerationManifest.parse(allocator, "/unused", input);
    defer parsed.deinit();
    try std.testing.expectEqual(@as(?u32, null), parsed.generation);
}

test "getNextGenerationNumber with existing generations" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const allocator = test_env.ctx.allocator;

    // Create profile directory (simulating /mere/profiles/system/)
    const profile_dir = try std.fs.path.join(allocator, &.{ test_env.path, "profiles", "system" });
    defer allocator.free(profile_dir);
    var profile_dir_handle = try path_mod.makePathAndOpenDir(profile_dir);
    profile_dir_handle.close(path_mod.currentIo());

    // Create some generation directories using new gen-N naming
    const gen1 = try std.fs.path.join(allocator, &.{ profile_dir, "gen-1" });
    defer allocator.free(gen1);
    var gen1_dir = try path_mod.makePathAndOpenDir(gen1);
    gen1_dir.close(path_mod.currentIo());

    const gen5 = try std.fs.path.join(allocator, &.{ profile_dir, "gen-5" });
    defer allocator.free(gen5);
    var gen5_dir = try path_mod.makePathAndOpenDir(gen5);
    gen5_dir.close(path_mod.currentIo());

    const gen3 = try std.fs.path.join(allocator, &.{ profile_dir, "gen-3" });
    defer allocator.free(gen3);
    var gen3_dir = try path_mod.makePathAndOpenDir(gen3);
    gen3_dir.close(path_mod.currentIo());

    // Also create a non-matching directory (should be ignored)
    const other = try std.fs.path.join(allocator, &.{ profile_dir, "other-dir" });
    defer allocator.free(other);
    var other_dir = try path_mod.makePathAndOpenDir(other);
    other_dir.close(path_mod.currentIo());

    const next = try getNextGenerationNumber(&test_env.ctx, profile_dir);
    try std.testing.expectEqual(@as(u32, 6), next);
}

test "getNextGenerationNumber with no generations" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const allocator = test_env.ctx.allocator;

    // Create empty profile directory
    const profile_dir = try std.fs.path.join(allocator, &.{ test_env.path, "profiles", "system" });
    defer allocator.free(profile_dir);
    var profile_dir_handle = try path_mod.makePathAndOpenDir(profile_dir);
    profile_dir_handle.close(path_mod.currentIo());

    const next = try getNextGenerationNumber(&test_env.ctx, profile_dir);
    try std.testing.expectEqual(@as(u32, 1), next);
}

test "getNextGenerationNumber with nonexistent profile dir" {
    var ctx = mere.Context.init(std.testing.allocator, "/");
    defer ctx.deinit();
    const result = getNextGenerationNumber(&ctx, "/nonexistent/profiles/system");
    try std.testing.expectError(GenerationError.ProfilesNotFound, result);
}

test "writeManifest and readManifest" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const allocator = test_env.ctx.allocator;

    // Create generation directory (new nested layout: profile/gen-N)
    const gen_dir = try std.fs.path.join(allocator, &.{ test_env.path, "profiles", "system", "gen-1" });
    defer allocator.free(gen_dir);
    var gen_dir_handle = try path_mod.makePathAndOpenDir(gen_dir);
    gen_dir_handle.close(path_mod.currentIo());

    // Create and write manifest
    var manifest = GenerationManifest.init(allocator, 1);
    defer manifest.deinit();

    try manifest.addPackage(
        "test-pkg",
        "1.0.0",
        1,
        "x86_64",
        "/mere/store/abc-test-pkg-1.0.0/",
        "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",
    );

    try writeManifest(&test_env.ctx, gen_dir, &manifest);

    // Read it back
    const store_root = try std.fs.path.join(allocator, &.{ test_env.path, "mere", "store" });
    defer allocator.free(store_root);
    var read_manifest = try readManifest(&test_env.ctx, store_root, gen_dir);
    defer read_manifest.deinit();

    try std.testing.expectEqual(@as(?u32, 1), read_manifest.generation);
    try std.testing.expectEqual(@as(usize, 1), read_manifest.packages.items.len);
    try std.testing.expectEqualStrings("test-pkg", read_manifest.packages.items[0].name);
}

test "writeRealization and readRealization" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const allocator = test_env.ctx.allocator;
    const gen_dir = try std.fs.path.join(allocator, &.{ test_env.path, "profiles", "system", "gen-1" });
    defer allocator.free(gen_dir);
    var gen_dir_handle = try path_mod.makePathAndOpenDir(gen_dir);
    gen_dir_handle.close(path_mod.currentIo());

    var realization = RealizationData.init(allocator);
    defer realization.deinit();
    try realization.addEntry("usr/bin/tool", 0);
    try realization.addEntry("usr/lib/libhello.so", 1);
    try realization.canonicalize();

    try writeRealization(&test_env.ctx, gen_dir, &realization);

    var read_realization = try readRealization(allocator, gen_dir);
    defer read_realization.deinit();

    try std.testing.expectEqual(@as(usize, 2), read_realization.entries.items.len);
    try std.testing.expectEqualStrings("usr/bin/tool", read_realization.entries.items[0].path);
    try std.testing.expectEqual(@as(u32, 0), read_realization.entries.items[0].owner_package_index);
    try std.testing.expectEqualStrings("usr/lib/libhello.so", read_realization.entries.items[1].path);
    try std.testing.expectEqual(@as(u32, 1), read_realization.entries.items[1].owner_package_index);
}

test "getGenerationPath" {
    const allocator = std.testing.allocator;

    // getGenerationPath now takes profile_dir (not profiles_dir) and returns gen-N
    const path = try getGenerationPath(allocator, "/mere/profiles/system", 42);
    defer allocator.free(path);

    try std.testing.expectEqualStrings("/mere/profiles/system/gen-42", path);
}

test "getProfilePath" {
    const allocator = std.testing.allocator;

    const path = try getProfilePath(allocator, "/mere/profiles", "system");
    defer allocator.free(path);

    try std.testing.expectEqualStrings("/mere/profiles/system", path);

    const dev_path = try getProfilePath(allocator, "/mere/profiles", "dev");
    defer allocator.free(dev_path);

    try std.testing.expectEqualStrings("/mere/profiles/dev", dev_path);
}

test "parseGenerationNumber" {
    try std.testing.expectEqual(@as(?u32, 1), parseGenerationNumber("gen-1"));
    try std.testing.expectEqual(@as(?u32, 42), parseGenerationNumber("gen-42"));
    try std.testing.expectEqual(@as(?u32, 999), parseGenerationNumber("gen-999"));
    try std.testing.expectEqual(@as(?u32, null), parseGenerationNumber("system-1"));
    try std.testing.expectEqual(@as(?u32, null), parseGenerationNumber("gen-"));
    try std.testing.expectEqual(@as(?u32, null), parseGenerationNumber("gen-abc"));
    try std.testing.expectEqual(@as(?u32, null), parseGenerationNumber("gen-4294967296"));
    try std.testing.expectEqual(@as(?u32, null), parseGenerationNumber("other"));
    // Only the name mere gives a generation is one.
    try std.testing.expectEqual(@as(?u32, 0), parseGenerationNumber("gen-0"));
    for ([_][]const u8{ "gen-01", "gen-00", "gen-+1", "gen-1_0", "gen-3.staging" }) |name| {
        try std.testing.expectEqual(@as(?u32, null), parseGenerationNumber(name));
    }
}

test "formatGenerationName" {
    const allocator = std.testing.allocator;

    const name1 = try formatGenerationName(allocator, 1);
    defer allocator.free(name1);
    try std.testing.expectEqualStrings("gen-1", name1);

    const name42 = try formatGenerationName(allocator, 42);
    defer allocator.free(name42);
    try std.testing.expectEqualStrings("gen-42", name42);
}

// gen-1, gen-5 exist → next generation is gen-6 (max + 1, not gap-filling)
test "getNextGenerationNumber handles gaps in sequence" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const allocator = test_env.ctx.allocator;

    // Create profile directory
    const profile_dir = try std.fs.path.join(allocator, &.{ test_env.path, "profiles", "system" });
    defer allocator.free(profile_dir);
    var profile_dir_handle = try path_mod.makePathAndOpenDir(profile_dir);
    profile_dir_handle.close(path_mod.currentIo());

    // Create gen-1 and gen-5 (gap: 2, 3, 4 missing)
    const gen1 = try std.fs.path.join(allocator, &.{ profile_dir, "gen-1" });
    defer allocator.free(gen1);
    var gen1_dir = try path_mod.makePathAndOpenDir(gen1);
    gen1_dir.close(path_mod.currentIo());

    const gen5 = try std.fs.path.join(allocator, &.{ profile_dir, "gen-5" });
    defer allocator.free(gen5);
    var gen5_dir = try path_mod.makePathAndOpenDir(gen5);
    gen5_dir.close(path_mod.currentIo());

    // Next should be 6 (max(1,5) + 1), not 2 (gap-filling)
    const next = try getNextGenerationNumber(&test_env.ctx, profile_dir);
    try std.testing.expectEqual(@as(u32, 6), next);
}

test "encodeLock escapes names and constraints so they read back unchanged" {
    const allocator = std.testing.allocator;
    var manifest = GenerationManifest.init(allocator, 1);
    defer manifest.deinit();
    try manifest.addPackageWithIntent("we\"ird\\name", "1.0", 1, "x86_64", "/mere/store/abc-weird", "abc", true, ">=1\" injected=\"x\n");
    const encoded = try manifest.encodeLock(allocator);
    defer allocator.free(encoded);
    const specs = try parseProfilePackageSpecs(allocator, encoded);
    defer {
        for (specs) |*spec| @constCast(spec).deinit(allocator);
        allocator.free(specs);
    }
    try std.testing.expectEqual(@as(usize, 1), specs.len);
    try std.testing.expectEqualStrings("we\"ird\\name", specs[0].name);
    try std.testing.expectEqualStrings(">=1\" injected=\"x\n", specs[0].constraint_expr.?);
}

fn expectLockedInPlace(original: []const u8, expected: ?[]const u8) !void {
    const allocator = std.testing.allocator;
    var manifest = GenerationManifest.init(allocator, 1);
    defer manifest.deinit();
    try manifest.addPackageWithIntent("make", "4.4", 1, "x86_64", "", "aa", true, ">=4");
    try manifest.addPackageWithIntent("zlib", "1.3", 2, "x86_64", "", "cc", false, null);
    try manifest.addPackageWithIntent("busybox", "1.36", 1, "x86_64", "", "bb", true, null);
    const encoded = try manifest.encodeLockInPlace(allocator, original);
    defer if (encoded) |bytes| allocator.free(bytes);
    if (expected) |text| {
        try std.testing.expectEqualStrings(text, encoded orelse return error.TestUnexpectedResult);
    } else {
        try std.testing.expect(encoded == null);
    }
}

test "encodeLockInPlace changes package entries and keeps the rest of the file" {
    try expectLockedInPlace(
        \\// Build tools for this project.
        \\profile {
        \\
        \\  // The make the build scripts expect.
        \\  package "make" constraint=">=4" // keep at 4.x
        \\  package "old-dep" version="1" release=1 content-hash="dd" requested=#false
        \\  /- package "disabled"
        \\  package "busybox"
        \\}
        \\
    ,
        \\// Build tools for this project.
        \\profile {
        \\
        \\  // The make the build scripts expect.
        \\  package "make" version="4.4" release=1 content-hash="aa" requested=#true constraint=">=4" // keep at 4.x
        \\  /- package "disabled"
        \\  package "busybox" version="1.36" release=1 content-hash="bb" requested=#true
        \\  package "zlib" version="1.3" release=2 content-hash="cc" requested=#false
        \\}
        \\
    );
}

test "encodeLockInPlace gives the same bytes when locked again" {
    const locked =
        \\profile {
        \\    package "make" version="4.4" release=1 content-hash="aa" requested=#true constraint=">=4"
        \\    package "busybox" version="1.36" release=1 content-hash="bb" requested=#true
        \\    package "zlib" version="1.3" release=2 content-hash="cc" requested=#false
        \\}
        \\
    ;
    try expectLockedInPlace(locked, locked);
}

test "encodeLockInPlace handles a one-line profile and declines layouts it cannot follow" {
    try expectLockedInPlace("profile { package \"make\"; package \"busybox\" }\n",
        \\profile { package "make" version="4.4" release=1 content-hash="aa" requested=#true constraint=">=4"; package "busybox" version="1.36" release=1 content-hash="bb" requested=#true 
        \\    package "zlib" version="1.3" release=2 content-hash="cc" requested=#false
        \\}
        \\
    );
    // A quoted node name is read by the parser but not by the scanner.
    try expectLockedInPlace("profile {\n    package \"make\"\n    \"package\" \"busybox\"\n}\n", null);
}

test "encodeLockInPlace removes entries cleanly and keeps the file's line endings" {
    // A dependency sharing a line with another entry leaves no stray `;`,
    // one alone on its line goes with its trailing comment, and a package
    // listed twice keeps its first entry.
    try expectLockedInPlace(
        \\profile {
        \\    package "old"; package make
        \\    package "gone" // pulled in by make
        \\    package "busybox"
        \\    package "make"
        \\    package "zlib" version="1.3" release=2 content-hash="cc" requested=#false
        \\}
        \\
    ,
        \\profile {
        \\    package "make" version="4.4" release=1 content-hash="aa" requested=#true constraint=">=4"
        \\    package "busybox" version="1.36" release=1 content-hash="bb" requested=#true
        \\    package "zlib" version="1.3" release=2 content-hash="cc" requested=#false
        \\}
        \\
    );
    try expectLockedInPlace("profile {\r\n    package \"make\"\r\n    package \"busybox\"\r\n}\r\n", "profile {\r\n" ++
        "    package \"make\" version=\"4.4\" release=1 content-hash=\"aa\" requested=#true constraint=\">=4\"\r\n" ++
        "    package \"busybox\" version=\"1.36\" release=1 content-hash=\"bb\" requested=#true\r\n" ++
        "    package \"zlib\" version=\"1.3\" release=2 content-hash=\"cc\" requested=#false\r\n}\r\n");
    // A name the encoder does not decode is not trusted to match.
    try expectLockedInPlace("profile {\n    package \"ma\\u{6b}e\"\n    package \"busybox\"\n}\n", null);
}
