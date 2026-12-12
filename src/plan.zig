//! What a change to a profile does, package by package: which packages it
//! adds, removes, upgrades, downgrades or replaces, from which artifact to
//! which, and why a package that was not asked for is part of it.
//!
//! A plan is computed from two sets of members, the profile's current state
//! and the state a resolution would publish, so a preview and an applied run
//! that start from the same inputs describe the same change.

const std = @import("std");
const version = @import("version.zig");

pub const Change = enum {
    add,
    upgrade,
    downgrade,
    /// The same version and release from a different artifact, such as a
    /// rebuild.
    replace,
    remove,

    pub fn label(self: Change) []const u8 {
        return @tagName(self);
    }
};

pub const Artifact = struct {
    version: []const u8,
    release: u32,
    content_hash: []const u8,
};

/// One package in the state before or after the change.
pub const Member = struct {
    name: []const u8,
    version: []const u8,
    release: u32,
    content_hash: []const u8,
    /// Asked for by the user, as opposed to needed by another package.
    requested: bool,
    /// The names this package depends on directly. Only the state after the
    /// change needs them.
    dependency_names: []const []const u8 = &.{},
};

pub const Entry = struct {
    name: []const u8,
    change: Change,
    /// Absent for an added package.
    old: ?Artifact,
    /// Absent for a removed package.
    new: ?Artifact,
    /// For an entry still present after the change, whether it was asked for;
    /// for a removed one, whether it had been.
    requested: bool,
    /// For a package present after the change: the packages in that state
    /// that depend on it directly, sorted by name.
    needed_by: []const []const u8,
};

/// Entries borrow names and artifacts from the members they were computed
/// from, which must outlive the plan.
pub const Plan = struct {
    allocator: std.mem.Allocator,
    /// Ordered by change (adds first, removals last), then by name.
    entries: []Entry,
    /// Packages present before and after with the same artifact.
    unchanged: usize,

    pub fn deinit(self: *Plan) void {
        for (self.entries) |entry| self.allocator.free(entry.needed_by);
        self.allocator.free(self.entries);
        self.* = undefined;
    }

    pub fn isEmpty(self: *const Plan) bool {
        return self.entries.len == 0;
    }
};

/// A plan recorded for the profile it changes. It owns its strings, unlike
/// `Plan`, so it outlives the members it was computed from.
pub const Recorded = struct {
    profile: []const u8,
    entries: []const Entry,
    unchanged: usize,
};

/// Copies of the plans an operation computed, in the order it computed them,
/// so a caller can return them after the operation's own state is gone.
/// Everything is allocated in one arena, freed by `deinit`.
pub const Collector = struct {
    arena: std.heap.ArenaAllocator,
    plans: std.ArrayList(Recorded) = .empty,
    /// The system profile's change was, or with a dry run would be, made in
    /// the store only, its activation deferred until a privileged run.
    activation_deferred: bool = false,
    /// A plan was computed but could not be listed or recorded, so `plans`
    /// is missing a change the operation made.
    incomplete: bool = false,

    pub fn init(child_allocator: std.mem.Allocator) Collector {
        return .{ .arena = .init(child_allocator) };
    }

    pub fn deinit(self: *Collector) void {
        self.arena.deinit();
        self.* = undefined;
    }

    /// The allocator the recorded plans live in, for anything that must last
    /// as long as they do.
    pub fn allocator(self: *Collector) std.mem.Allocator {
        return self.arena.allocator();
    }

    pub fn record(self: *Collector, profile: []const u8, plan: *const Plan) std.mem.Allocator.Error!void {
        const arena = self.arena.allocator();
        const entries = try arena.alloc(Entry, plan.entries.len);
        for (plan.entries, entries) |source, *copy| {
            const needed_by = try arena.alloc([]const u8, source.needed_by.len);
            for (source.needed_by, needed_by) |name, *name_copy| name_copy.* = try arena.dupe(u8, name);
            copy.* = .{
                .name = try arena.dupe(u8, source.name),
                .change = source.change,
                .old = try dupeArtifact(arena, source.old),
                .new = try dupeArtifact(arena, source.new),
                .requested = source.requested,
                .needed_by = needed_by,
            };
        }
        try self.plans.append(arena, .{
            .profile = try arena.dupe(u8, profile),
            .entries = entries,
            .unchanged = plan.unchanged,
        });
    }
};

fn dupeArtifact(arena: std.mem.Allocator, artifact: ?Artifact) std.mem.Allocator.Error!?Artifact {
    const source = artifact orelse return null;
    return .{
        .version = try arena.dupe(u8, source.version),
        .release = source.release,
        .content_hash = try arena.dupe(u8, source.content_hash),
    };
}

/// Compare the current state with the next one. Names are unique within each
/// state.
pub fn planChange(
    allocator: std.mem.Allocator,
    current: []const Member,
    next: []const Member,
) std.mem.Allocator.Error!Plan {
    var current_by_name = std.StringHashMap(*const Member).init(allocator);
    defer current_by_name.deinit();
    for (current) |*member| try current_by_name.put(member.name, member);

    var next_names = std.StringHashMap(void).init(allocator);
    defer next_names.deinit();
    for (next) |member| try next_names.put(member.name, {});

    var dependents = std.StringHashMap(std.ArrayList([]const u8)).init(allocator);
    defer {
        var it = dependents.valueIterator();
        while (it.next()) |list| list.deinit(allocator);
        dependents.deinit();
    }
    for (next) |member| {
        for (member.dependency_names) |dep_name| {
            // A package that provides its own name is not its own dependent.
            if (std.mem.eql(u8, dep_name, member.name)) continue;
            const slot = try dependents.getOrPut(dep_name);
            if (!slot.found_existing) slot.value_ptr.* = .empty;
            if (!containsName(slot.value_ptr.items, member.name)) {
                try slot.value_ptr.append(allocator, member.name);
            }
        }
    }

    var entries: std.ArrayList(Entry) = .empty;
    errdefer {
        for (entries.items) |entry| allocator.free(entry.needed_by);
        entries.deinit(allocator);
    }
    var unchanged: usize = 0;

    for (next) |member| {
        const new = artifactOf(member);
        const old_member = current_by_name.get(member.name);
        const change: Change = if (old_member) |old| blk: {
            if (std.mem.eql(u8, old.content_hash, member.content_hash)) {
                unchanged += 1;
                continue;
            }
            break :blk classify(old.*, member);
        } else .add;

        const needed_by = try ownedSortedNames(allocator, if (dependents.get(member.name)) |list| list.items else &.{});
        errdefer allocator.free(needed_by);
        try entries.append(allocator, .{
            .name = member.name,
            .change = change,
            .old = if (old_member) |old| artifactOf(old.*) else null,
            .new = new,
            .requested = member.requested,
            .needed_by = needed_by,
        });
    }

    for (current) |member| {
        if (next_names.contains(member.name)) continue;
        try entries.append(allocator, .{
            .name = member.name,
            .change = .remove,
            .old = artifactOf(member),
            .new = null,
            .requested = member.requested,
            .needed_by = &.{},
        });
    }

    std.mem.sort(Entry, entries.items, {}, entryLessThan);
    return .{
        .allocator = allocator,
        .entries = try entries.toOwnedSlice(allocator),
        .unchanged = unchanged,
    };
}

fn classify(old: Member, new: Member) Change {
    // A version that does not parse cannot be ordered. A different artifact
    // under it is still a change, and the operation selected it as newer.
    const order = version.comparePackageVersions(new.version, new.release, old.version, old.release) catch return .upgrade;
    return switch (order) {
        .greater => .upgrade,
        .less => .downgrade,
        .equal => .replace,
    };
}

fn artifactOf(member: Member) Artifact {
    return .{ .version = member.version, .release = member.release, .content_hash = member.content_hash };
}

fn containsName(names: []const []const u8, name: []const u8) bool {
    for (names) |existing| {
        if (std.mem.eql(u8, existing, name)) return true;
    }
    return false;
}

fn ownedSortedNames(allocator: std.mem.Allocator, names: []const []const u8) std.mem.Allocator.Error![]const []const u8 {
    const owned = try allocator.dupe([]const u8, names);
    std.mem.sort([]const u8, owned, {}, nameLessThan);
    return owned;
}

fn nameLessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

fn entryLessThan(_: void, a: Entry, b: Entry) bool {
    if (a.change != b.change) return @backingInt(a.change) < @backingInt(b.change);
    return nameLessThan({}, a.name, b.name);
}

const testing = std.testing;

fn testMember(name: []const u8, ver: []const u8, release: u32, content_hash: []const u8, requested: bool, deps: []const []const u8) Member {
    return .{ .name = name, .version = ver, .release = release, .content_hash = content_hash, .requested = requested, .dependency_names = deps };
}

test "planChange classifies each package and counts the unchanged ones" {
    const current = [_]Member{
        testMember("same", "1.0", 1, "h-same", true, &.{}),
        testMember("up", "1.0", 1, "h-up-1", true, &.{}),
        testMember("down", "2.0", 1, "h-down-2", true, &.{}),
        testMember("rebuilt", "1.0", 1, "h-rebuilt-a", true, &.{}),
        testMember("release", "1.0", 1, "h-release-1", true, &.{}),
        testMember("gone", "1.0", 1, "h-gone", false, &.{}),
    };
    const next = [_]Member{
        testMember("same", "1.0", 1, "h-same", true, &.{}),
        testMember("up", "1.1", 1, "h-up-2", true, &.{}),
        testMember("down", "1.9", 1, "h-down-1", true, &.{}),
        testMember("rebuilt", "1.0", 1, "h-rebuilt-b", true, &.{}),
        testMember("release", "1.0", 2, "h-release-2", true, &.{}),
        testMember("new", "0.1", 1, "h-new", true, &.{}),
    };
    var plan = try planChange(testing.allocator, &current, &next);
    defer plan.deinit();

    try testing.expectEqual(@as(usize, 1), plan.unchanged);
    const expected = [_]struct { []const u8, Change }{
        .{ "new", .add },
        .{ "release", .upgrade },
        .{ "up", .upgrade },
        .{ "down", .downgrade },
        .{ "rebuilt", .replace },
        .{ "gone", .remove },
    };
    try testing.expectEqual(expected.len, plan.entries.len);
    for (expected, plan.entries) |want, got| {
        try testing.expectEqualStrings(want[0], got.name);
        try testing.expectEqual(want[1], got.change);
    }

    const up = plan.entries[2];
    try testing.expectEqualStrings("1.0", up.old.?.version);
    try testing.expectEqualStrings("1.1", up.new.?.version);
    try testing.expect(plan.entries[0].old == null);
    const gone = plan.entries[5];
    try testing.expect(gone.new == null);
    try testing.expect(!gone.requested);
}

test "planChange records which packages need each one, without self-dependence" {
    const next = [_]Member{
        testMember("python", "3.12", 1, "h-py", true, &.{ "libffi", "zlib", "python" }),
        testMember("pip", "24", 1, "h-pip", true, &.{"python"}),
        testMember("openssl", "3", 1, "h-ssl", false, &.{"zlib"}),
        testMember("libffi", "3.4", 1, "h-ffi", false, &.{}),
        testMember("zlib", "1.3", 1, "h-z", false, &.{}),
    };
    var plan = try planChange(testing.allocator, &.{}, &next);
    defer plan.deinit();

    try testing.expectEqual(@as(usize, 5), plan.entries.len);
    for (plan.entries) |entry| {
        try testing.expectEqual(Change.add, entry.change);
        if (std.mem.eql(u8, entry.name, "zlib")) {
            try testing.expectEqual(@as(usize, 2), entry.needed_by.len);
            try testing.expectEqualStrings("openssl", entry.needed_by[0]);
            try testing.expectEqualStrings("python", entry.needed_by[1]);
        } else if (std.mem.eql(u8, entry.name, "python")) {
            try testing.expectEqual(@as(usize, 1), entry.needed_by.len);
            try testing.expectEqualStrings("pip", entry.needed_by[0]);
        } else if (std.mem.eql(u8, entry.name, "pip")) {
            try testing.expectEqual(@as(usize, 0), entry.needed_by.len);
        }
    }
}

test "planChange removes everything when the next state is empty" {
    const current = [_]Member{
        testMember("a", "1", 1, "h-a", true, &.{}),
        testMember("b", "1", 1, "h-b", false, &.{}),
    };
    var plan = try planChange(testing.allocator, &current, &.{});
    defer plan.deinit();
    try testing.expectEqual(@as(usize, 2), plan.entries.len);
    for (plan.entries) |entry| try testing.expectEqual(Change.remove, entry.change);
    try testing.expectEqual(@as(usize, 0), plan.unchanged);
}

test "planChange reports nothing for identical states" {
    const state = [_]Member{testMember("a", "1", 1, "h-a", true, &.{})};
    var plan = try planChange(testing.allocator, &state, &state);
    defer plan.deinit();
    try testing.expect(plan.isEmpty());
    try testing.expectEqual(@as(usize, 1), plan.unchanged);
}
