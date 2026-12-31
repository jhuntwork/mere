//! A profile's history: its generations, oldest first, each with when it
//! was made and how its packages differ from the generation it was made
//! from. Read from the profile's own directory, the same way for the system
//! profile and a named one (§15.3.1).

const std = @import("std");
const generation = @import("generation.zig");
const profile_layout = @import("profile_layout.zig");
const Context = @import("mere.zig").Context;

pub const Error = profile_layout.Error;

/// A package's version as a generation records it.
pub const Version = struct {
    version: []const u8,
    release: u32,
};

/// How one package differs between a generation and its base.
pub const Change = struct {
    package: []const u8,
    kind: Kind,
    /// Null when the package was added.
    from: ?Version,
    /// Null when the package was removed.
    to: ?Version,

    pub const Kind = enum {
        added,
        removed,
        /// A different version or release.
        changed,
        /// The same version and release with different content.
        rebuilt,
    };
};

pub const Entry = struct {
    number: u32,
    /// The profile's active generation.
    current: bool,
    /// Unix epoch seconds; null when the manifest could not be read.
    created_at: ?u64,
    /// How many packages it holds; null when the manifest could not be read.
    packages: ?usize,
    /// The generation `changes` are against: the one this generation was
    /// made from when that is still there and readable, otherwise the
    /// nearest older one that is. Null for the oldest, or when none is.
    base: ?u32,
    /// By package name. Empty when there is no base.
    changes: []const Change,
    /// Why the manifest could not be read; null when it was. Static text,
    /// or in the arena.
    problem: ?[]const u8,
};

pub const History = struct {
    arena: std.heap.ArenaAllocator,
    /// The profile's name, as the caller sets it; in the arena.
    profile: []const u8 = "",
    /// The profile is still in the single-root layout: it has no
    /// generations until its next change converts it.
    single_root: bool = false,
    /// Why no generation is active, for a broken profile; static text.
    problem: ?[]const u8 = null,
    /// Oldest first.
    entries: []const Entry = &.{},

    pub fn create(allocator: std.mem.Allocator) error{OutOfMemory}!*History {
        const history = try allocator.create(History);
        history.* = .{ .arena = std.heap.ArenaAllocator.init(allocator) };
        return history;
    }

    pub fn destroy(self: *History, allocator: std.mem.Allocator) void {
        self.arena.deinit();
        allocator.destroy(self);
    }
};

pub const ProfileKind = enum {
    /// Only `current` names the active generation, as for the system
    /// profile's own commands.
    system,
    /// The rules of §15.3.1 select it.
    named,
};

/// Read the history of the profile open as `dir`; `profile_dir` only names
/// it in records. A generation removed while it is read is left out. Caller
/// destroys the result with the Context's allocator.
pub fn readIn(ctx: *Context, store_root: []const u8, dir: std.Io.Dir, profile_dir: []const u8, kind: ProfileKind) Error!*History {
    const allocator = ctx.allocator;
    const history = try History.create(allocator);
    errdefer history.destroy(allocator);
    const a = history.arena.allocator();

    // What cannot be read is told in the history, not as a failure.
    const prior_record = ctx.diagnostic_context;
    const active: profile_layout.Active = profile_layout.resolveIn(ctx, store_root, dir, profile_dir) catch |err| switch (err) {
        // Only rule 3 reads a manifest, the highest generation's, when
        // there is no `current` and no `root/`. One that cannot be read
        // selects nothing by rule 3, so rules 4 and 5 decide by the count,
        // and its entry below says why instead of the whole history failing.
        error.PermissionDenied => blk: {
            ctx.diagnostic_context = prior_record;
            const all = try profile_layout.listGenerationsIn(ctx, dir, profile_dir);
            defer allocator.free(all);
            break :blk switch (all.len) {
                0 => .none,
                1 => .{ .realization = .{ .rule = .only_generation, .generation = all[0] } },
                else => .{ .broken = .lost_current },
            };
        },
        else => return err,
    };
    const active_number: ?u32 = switch (active) {
        .realization => |r| if (kind == .system and r.rule != .current) null else r.generation,
        .broken => |why| blk: {
            history.problem = why.describe();
            break :blk null;
        },
        .none => null,
    };
    if (kind == .named and active == .realization and active.realization.rule == .single_root) history.single_root = true;

    const numbers = try profile_layout.listGenerationsIn(ctx, dir, profile_dir);
    defer allocator.free(numbers);
    const manifests = try allocator.alloc(?generation.GenerationManifest, numbers.len);
    @memset(manifests, null);
    defer {
        for (manifests) |*slot| if (slot.*) |*manifest| manifest.deinit();
        allocator.free(manifests);
    }
    var entries: std.ArrayList(Entry) = .empty;
    for (numbers, manifests) |number, *slot| {
        var entry: Entry = .{
            .number = number,
            .current = active_number == number,
            .created_at = null,
            .packages = null,
            .base = null,
            .changes = &.{},
            .problem = null,
        };
        if (profile_layout.readGenerationManifest(ctx, store_root, dir, profile_dir, number)) |manifest| {
            slot.* = manifest;
            entry.created_at = manifest.created_at;
            entry.packages = manifest.packages.items.len;
        } else |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            defer ctx.diagnostic_context = prior_record;
            switch (err) {
                // Removed since it was listed, such as by `mere store clean`,
                // or still there without a manifest.
                error.GenerationNotFound => if (generationGone(dir, number)) continue else {
                    entry.problem = "it has no manifest";
                },
                error.PermissionDenied => entry.problem = "its manifest could not be read: permission denied",
                error.UnsafeManifest => entry.problem = "its manifest is not a regular file of a safe size",
                error.InvalidManifest, error.ParseError => entry.problem = "its manifest is not valid",
                else => entry.problem = try a.print("its manifest could not be read: {s}", .{ctx.reasonFor(err)}),
            }
        }
        try entries.append(a, entry);
    }

    // Bases and changes, once every manifest that can be read has been.
    for (entries.items) |*entry| {
        const manifest = manifestOf(numbers, manifests, entry.number) orelse continue;
        const base_number = baseOf(numbers, manifests, entry.number, manifest.parent_generation) orelse continue;
        const base = manifestOf(numbers, manifests, base_number).?;
        entry.base = base_number;
        entry.changes = try diff(a, base.packages.items, manifest.packages.items);
    }

    history.entries = entries.items;
    return history;
}

/// Whether `gen-<number>` no longer exists. Anything else, including a
/// failure to look, keeps it listed.
fn generationGone(dir: std.Io.Dir, number: u32) bool {
    var gen_dir = profile_layout.openGeneration(dir, number) catch |err| return err == error.FileNotFound;
    gen_dir.close(@import("path.zig").currentIo());
    return false;
}

fn manifestOf(numbers: []const u32, manifests: []const ?generation.GenerationManifest, number: u32) ?*const generation.GenerationManifest {
    const index = std.mem.findScalar(u32, numbers, number) orelse return null;
    return if (manifests[index]) |*manifest| manifest else null;
}

/// The generation `number` is compared with: its recorded parent when that
/// is older and readable, otherwise the nearest older readable generation.
fn baseOf(numbers: []const u32, manifests: []const ?generation.GenerationManifest, number: u32, parent: ?u32) ?u32 {
    if (parent) |p| {
        if (p < number and manifestOf(numbers, manifests, p) != null) return p;
    }
    var best: ?u32 = null;
    for (numbers, manifests) |candidate, manifest| {
        if (candidate < number and manifest != null) best = candidate;
    }
    return best;
}

fn lessByName(_: void, lhs: *const generation.PackageEntry, rhs: *const generation.PackageEntry) bool {
    return std.mem.order(u8, lhs.name, rhs.name) == .lt;
}

fn sortedByName(a: std.mem.Allocator, packages: []const generation.PackageEntry) error{OutOfMemory}![]*const generation.PackageEntry {
    const sorted = try a.alloc(*const generation.PackageEntry, packages.len);
    for (packages, sorted) |*package, *slot| slot.* = package;
    std.mem.sort(*const generation.PackageEntry, sorted, {}, lessByName);
    return sorted;
}

fn versionOf(a: std.mem.Allocator, package: *const generation.PackageEntry) error{OutOfMemory}!Version {
    return .{ .version = try a.dupe(u8, package.version), .release = package.release };
}

/// How `next` differs from `base`, by package name. The changes and their
/// text are allocated from the arena `a`, so they outlive the manifests.
pub fn diff(a: std.mem.Allocator, base: []const generation.PackageEntry, next: []const generation.PackageEntry) error{OutOfMemory}![]const Change {
    const old = try sortedByName(a, base);
    const new = try sortedByName(a, next);
    var changes: std.ArrayList(Change) = .empty;
    var i: usize = 0;
    var j: usize = 0;
    while (i < old.len or j < new.len) {
        const order: std.math.Order = if (i == old.len)
            .gt
        else if (j == new.len)
            .lt
        else
            std.mem.order(u8, old[i].name, new[j].name);
        switch (order) {
            .lt => {
                try changes.append(a, .{ .package = try a.dupe(u8, old[i].name), .kind = .removed, .from = try versionOf(a, old[i]), .to = null });
                i += 1;
            },
            .gt => {
                try changes.append(a, .{ .package = try a.dupe(u8, new[j].name), .kind = .added, .from = null, .to = try versionOf(a, new[j]) });
                j += 1;
            },
            .eq => {
                const was = old[i];
                const now = new[j];
                const kind: ?Change.Kind = if (!std.mem.eql(u8, was.version, now.version) or was.release != now.release)
                    .changed
                else if (!std.mem.eql(u8, was.content_hash, now.content_hash))
                    .rebuilt
                else
                    null;
                if (kind) |k| try changes.append(a, .{ .package = try a.dupe(u8, now.name), .kind = k, .from = try versionOf(a, was), .to = try versionOf(a, now) });
                i += 1;
                j += 1;
            },
        }
    }
    return changes.items;
}

fn testEntry(name: []const u8, version: []const u8, release: u32, hash: []const u8) generation.PackageEntry {
    return .{ .name = name, .version = version, .release = release, .arch = "x86_64", .store_path = "", .content_hash = hash };
}

test "diff reports added, removed, changed and rebuilt packages by name" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const base = [_]generation.PackageEntry{
        testEntry("zlib", "1.3.1", 1, "a"),
        testEntry("curl", "8.10.0", 1, "a"),
        testEntry("busybox", "1.36", 1, "a"),
        testEntry("musl", "1.2.5", 1, "a"),
    };
    const next = [_]generation.PackageEntry{
        testEntry("musl", "1.2.5", 1, "b"),
        testEntry("zlib", "1.3.1", 2, "a"),
        testEntry("busybox", "1.36", 1, "a"),
        testEntry("jq", "1.7", 1, "a"),
    };
    const changes = try diff(arena.allocator(), &base, &next);
    try std.testing.expectEqual(@as(usize, 4), changes.len);
    try std.testing.expectEqualStrings("curl", changes[0].package);
    try std.testing.expectEqual(Change.Kind.removed, changes[0].kind);
    try std.testing.expectEqualStrings("8.10.0", changes[0].from.?.version);
    try std.testing.expect(changes[0].to == null);
    try std.testing.expectEqualStrings("jq", changes[1].package);
    try std.testing.expectEqual(Change.Kind.added, changes[1].kind);
    try std.testing.expect(changes[1].from == null);
    try std.testing.expectEqualStrings("musl", changes[2].package);
    try std.testing.expectEqual(Change.Kind.rebuilt, changes[2].kind);
    try std.testing.expectEqualStrings("zlib", changes[3].package);
    try std.testing.expectEqual(Change.Kind.changed, changes[3].kind);
    try std.testing.expectEqual(@as(u32, 1), changes[3].from.?.release);
    try std.testing.expectEqual(@as(u32, 2), changes[3].to.?.release);

    try std.testing.expectEqual(@as(usize, 0), (try diff(arena.allocator(), &base, &base)).len);
}

test "baseOf prefers the recorded parent and falls back to the nearest older readable generation" {
    const numbers = [_]u32{ 1, 2, 4, 5 };
    var manifests = [_]?generation.GenerationManifest{ undefined, undefined, null, undefined };
    for (&manifests, 0..) |*m, k| {
        if (k == 2) continue;
        m.* = generation.GenerationManifest.init(std.testing.allocator, numbers[k]);
    }
    defer for (&manifests) |*m| if (m.*) |*manifest| manifest.deinit();

    // Made from gen-1 after a rollback: compared with gen-1.
    try std.testing.expectEqual(@as(?u32, 1), baseOf(&numbers, &manifests, 5, 1));
    // The parent is unreadable (gen-4) or gone (gen-3): the nearest older
    // readable generation.
    try std.testing.expectEqual(@as(?u32, 2), baseOf(&numbers, &manifests, 5, 4));
    try std.testing.expectEqual(@as(?u32, 2), baseOf(&numbers, &manifests, 4, 3));
    // A parent that is not older is not trusted.
    try std.testing.expectEqual(@as(?u32, 2), baseOf(&numbers, &manifests, 5, 5));
    // The oldest has none.
    try std.testing.expectEqual(@as(?u32, null), baseOf(&numbers, &manifests, 1, null));
}
