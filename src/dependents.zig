//! Why a package is in a profile: the packages that need it, and for each
//! requested package that needs it, the shortest chain of dependencies that
//! leads from it to the package.

const std = @import("std");

/// A package in a profile and the packages it depends on directly.
pub const Node = struct {
    name: []const u8,
    dependencies: []const []const u8,
};

pub const Answer = struct {
    /// The packages that depend on it directly, sorted by name.
    needed_by: []const []const u8,
    /// One chain per requested package that needs it, sorted by that
    /// package's name. A chain runs from the package to the requested one:
    /// each name depends directly on the one before it.
    chains: []const []const []const u8,
    allocator: std.mem.Allocator,

    pub fn deinit(self: *Answer) void {
        self.allocator.free(self.needed_by);
        for (self.chains) |chain| self.allocator.free(chain);
        self.allocator.free(self.chains);
        self.* = undefined;
    }
};

/// Explain `target` among `nodes`. `requested` names the packages that were
/// asked for. The answer borrows its names from `nodes`.
pub fn explain(
    allocator: std.mem.Allocator,
    nodes: []const Node,
    requested: []const []const u8,
    target: []const u8,
) error{OutOfMemory}!Answer {
    // Which nodes depend directly on each name. A package that provides
    // its own name is not its own dependent.
    var dependents = std.StringHashMap(std.ArrayList([]const u8)).init(allocator);
    defer {
        var it = dependents.valueIterator();
        while (it.next()) |list| list.deinit(allocator);
        dependents.deinit();
    }
    for (nodes) |node| {
        for (node.dependencies) |dep| {
            if (std.mem.eql(u8, dep, node.name)) continue;
            const entry = try dependents.getOrPut(dep);
            if (!entry.found_existing) entry.value_ptr.* = .empty;
            if (!contains(entry.value_ptr.items, node.name)) try entry.value_ptr.append(allocator, node.name);
        }
    }

    const direct = if (dependents.get(target)) |list| list.items else &.{};
    const needed_by = try allocator.dupe([]const u8, direct);
    errdefer allocator.free(needed_by);
    std.mem.sort([]const u8, needed_by, {}, lessThan);

    // Breadth first from the target along "is needed by", so the first time
    // a package is reached is by a shortest chain. `parent` records the
    // package each one was reached from.
    var parent = std.StringHashMap([]const u8).init(allocator);
    defer parent.deinit();
    var queue: std.ArrayList([]const u8) = .empty;
    defer queue.deinit(allocator);
    try parent.put(target, target);
    try queue.append(allocator, target);
    var head: usize = 0;
    // Each name in sorted order, so ties between chains of equal length
    // resolve the same way on every run.
    var order: std.ArrayList([]const u8) = .empty;
    defer order.deinit(allocator);
    while (head < queue.items.len) : (head += 1) {
        const current = queue.items[head];
        const next = if (dependents.get(current)) |list| list.items else continue;
        order.clearRetainingCapacity();
        try order.appendSlice(allocator, next);
        std.mem.sort([]const u8, order.items, {}, lessThan);
        for (order.items) |dependent| {
            const entry = try parent.getOrPut(dependent);
            if (entry.found_existing) continue;
            entry.value_ptr.* = current;
            try queue.append(allocator, dependent);
        }
    }

    var roots: std.ArrayList([]const u8) = .empty;
    defer roots.deinit(allocator);
    for (requested) |name| {
        if (std.mem.eql(u8, name, target) or !parent.contains(name) or contains(roots.items, name)) continue;
        try roots.append(allocator, name);
    }
    std.mem.sort([]const u8, roots.items, {}, lessThan);

    const chains = try allocator.alloc([]const []const u8, roots.items.len);
    var built: usize = 0;
    errdefer {
        for (chains[0..built]) |chain| allocator.free(chain);
        allocator.free(chains);
    }
    var path: std.ArrayList([]const u8) = .empty;
    defer path.deinit(allocator);
    for (roots.items) |root| {
        path.clearRetainingCapacity();
        var at = root;
        while (true) {
            try path.append(allocator, at);
            if (std.mem.eql(u8, at, target)) break;
            at = parent.get(at).?;
        }
        std.mem.reverse([]const u8, path.items);
        chains[built] = try allocator.dupe([]const u8, path.items);
        built += 1;
    }

    return .{ .needed_by = needed_by, .chains = chains, .allocator = allocator };
}

fn contains(names: []const []const u8, name: []const u8) bool {
    for (names) |candidate| {
        if (std.mem.eql(u8, candidate, name)) return true;
    }
    return false;
}

fn lessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

const testing = std.testing;

fn expectChain(want: []const []const u8, got: []const []const u8) !void {
    try testing.expectEqual(want.len, got.len);
    for (want, got) |w, g| try testing.expectEqualStrings(w, g);
}

// git -> curl -> zlib, python -> zlib, curl -> openssl, and zlib needs
// nothing. git and python were asked for.
const sample = [_]Node{
    .{ .name = "git", .dependencies = &.{ "curl", "zlib" } },
    .{ .name = "curl", .dependencies = &.{ "zlib", "openssl" } },
    .{ .name = "python", .dependencies = &.{ "zlib", "python" } },
    .{ .name = "zlib", .dependencies = &.{} },
    .{ .name = "openssl", .dependencies = &.{} },
};

test "explain lists direct dependents and the shortest chain to each requested package" {
    var answer = try explain(testing.allocator, &sample, &.{ "python", "git" }, "zlib");
    defer answer.deinit();
    try expectChain(&.{ "curl", "git", "python" }, answer.needed_by);
    try testing.expectEqual(@as(usize, 2), answer.chains.len);
    // git needs zlib directly, so the chain through curl is not shown.
    try expectChain(&.{ "zlib", "git" }, answer.chains[0]);
    try expectChain(&.{ "zlib", "python" }, answer.chains[1]);
}

test "explain follows a chain through packages nobody asked for" {
    var answer = try explain(testing.allocator, &sample, &.{"git"}, "openssl");
    defer answer.deinit();
    try expectChain(&.{"curl"}, answer.needed_by);
    try testing.expectEqual(@as(usize, 1), answer.chains.len);
    try expectChain(&.{ "openssl", "curl", "git" }, answer.chains[0]);
}

test "explain gives a requested package that nothing needs no chains" {
    var answer = try explain(testing.allocator, &sample, &.{ "python", "git" }, "python");
    defer answer.deinit();
    // python lists itself; that does not make it its own dependent.
    try testing.expectEqual(@as(usize, 0), answer.needed_by.len);
    try testing.expectEqual(@as(usize, 0), answer.chains.len);
}

test "explain survives a dependency cycle" {
    const cycle = [_]Node{
        .{ .name = "a", .dependencies = &.{"b"} },
        .{ .name = "b", .dependencies = &.{"a"} },
        .{ .name = "app", .dependencies = &.{"a"} },
    };
    var answer = try explain(testing.allocator, &cycle, &.{"app"}, "b");
    defer answer.deinit();
    try expectChain(&.{"a"}, answer.needed_by);
    try expectChain(&.{ "b", "a", "app" }, answer.chains[0]);
}

fn sweepExplain(allocator: std.mem.Allocator) !void {
    var answer = try explain(allocator, &sample, &.{ "python", "git" }, "zlib");
    answer.deinit();
}

test "explain releases its allocations on every failure point" {
    try testing.checkAllAllocationFailures(testing.allocator, sweepExplain, .{});
}
