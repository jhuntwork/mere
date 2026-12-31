//! `mere rollback`: which generation a rollback returns a profile to, and
//! how its packages differ from the active generation's.

const std = @import("std");
const history_mod = @import("history.zig");
const profile_layout = @import("profile_layout.zig");
const Context = @import("mere.zig").Context;

const History = history_mod.History;
const Change = history_mod.Change;

pub const Error = profile_layout.Error;

/// A rollback, worked out before anything changes.
pub const Plan = struct {
    arena: std.heap.ArenaAllocator,
    /// The profile's name, as the caller sets it; in the arena.
    profile: []const u8 = "",
    /// The active generation.
    from: u32,
    /// The generation to activate. Equal to `from` when it already is.
    to: u32,
    /// How `to`'s packages differ from `from`'s, by package name; null when
    /// the active generation's manifest could not be read.
    changes: ?[]const Change,
    /// `--dry-run`: nothing was activated.
    dry_run: bool = false,
    /// What activating a system generation did to /etc and boot artifacts;
    /// null for a named profile and when nothing was activated.
    system: ?System = null,

    pub const System = struct {
        etc_copied: usize,
        etc_unchanged: usize,
        etc_differing: usize,
        boot_artifacts_staged: usize,
    };

    pub fn destroy(self: *Plan, allocator: std.mem.Allocator) void {
        self.arena.deinit();
        allocator.destroy(self);
    }
};

/// Why a profile cannot be rolled back.
pub const Refusal = struct {
    reason: Reason,
    /// Null when the reason says it all. As the history it came from has it.
    detail: ?[]const u8 = null,
    /// For `not_found`, the generation that cannot be used.
    generation: u32 = 0,

    pub const Reason = enum {
        /// No generation is active: none yet, a broken profile, or a named
        /// profile still in the single-root layout.
        no_active,
        /// No generation was given and the active one was made from none
        /// that is still there and readable.
        no_earlier,
        /// The generation asked for does not exist, or its manifest cannot
        /// be read.
        not_found,
    };
};

pub const Choice = union(enum) {
    /// Roll back from the first to the second; they are equal when the one
    /// asked for is already active.
    go: struct { from: u32, to: u32 },
    refused: Refusal,
};

/// The generation to roll back to: `requested`, or else the generation the
/// active one was made from, as `history` reports it (its recorded parent
/// when that is still there and readable, otherwise the nearest older one
/// that is), or the nearest older readable one when the active generation's
/// own manifest cannot be read. Undoing a change made after an earlier
/// rollback so returns to the generation rolled back to, not to the one
/// rolled back from.
pub fn choose(history: *const History, requested: ?u32) Choice {
    const current = for (history.entries) |entry| {
        if (entry.current) break entry;
    } else return .{ .refused = .{
        .reason = .no_active,
        .detail = history.problem orelse if (history.single_root)
            "the profile is in the single-root layout and has no generations yet"
        else
            null,
    } };
    const to = requested orelse current.base orelse nearestOlderReadable(history, current.number) orelse return .{ .refused = .{
        .reason = .no_earlier,
        .detail = "the active generation is the oldest that can be read",
    } };
    if (to == current.number) return .{ .go = .{ .from = to, .to = to } };
    for (history.entries) |entry| {
        if (entry.number != to) continue;
        if (entry.problem) |problem| return .{ .refused = .{ .reason = .not_found, .detail = problem, .generation = to } };
        return .{ .go = .{ .from = current.number, .to = to } };
    }
    return .{ .refused = .{ .reason = .not_found, .generation = to } };
}

/// The newest readable generation older than `number`. History gives an
/// unreadable generation no base, and that is when a way back from it
/// matters most.
fn nearestOlderReadable(history: *const History, number: u32) ?u32 {
    var best: ?u32 = null;
    for (history.entries) |entry| {
        if (entry.number < number and entry.problem == null) best = @max(best orelse 0, entry.number);
    }
    return best;
}

pub const PlanError = Error || error{ NoActiveGeneration, NoEarlierGeneration, GenerationNotFound };

/// Work out the rollback of the profile open as `dir`, or fail with a record
/// saying why it is refused; `profile_dir` only names the profile in
/// records. Caller destroys the plan with the Context's allocator.
pub fn planIn(
    ctx: *Context,
    store_root: []const u8,
    dir: std.Io.Dir,
    profile_dir: []const u8,
    kind: history_mod.ProfileKind,
    requested: ?u32,
) PlanError!*Plan {
    const allocator = ctx.allocator;
    const history = try history_mod.readIn(ctx, store_root, dir, profile_dir, kind);
    defer history.destroy(allocator);
    const go = switch (choose(history, requested)) {
        .go => |go| go,
        .refused => |refusal| return refuse(ctx, profile_dir, refusal),
    };

    const plan = try allocator.create(Plan);
    plan.* = .{ .arena = std.heap.ArenaAllocator.init(allocator), .from = go.from, .to = go.to, .changes = &.{} };
    errdefer plan.destroy(allocator);
    if (go.from == go.to) return plan;
    const prior_record = ctx.diagnostic_context;
    var target = profile_layout.readGenerationManifest(ctx, store_root, dir, profile_dir, go.to) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // Gone or changed since the history was read.
        else => return refuse(ctx, profile_dir, .{ .reason = .not_found, .detail = ctx.reasonFor(err), .generation = go.to }),
    };
    defer target.deinit();
    var active = profile_layout.readGenerationManifest(ctx, store_root, dir, profile_dir, go.from) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // Rolling back from it is still possible, only not what changes.
        else => {
            ctx.diagnostic_context = prior_record;
            plan.changes = null;
            return plan;
        },
    };
    defer active.deinit();
    plan.changes = try history_mod.diff(plan.arena.allocator(), active.packages.items, target.packages.items);
    return plan;
}

fn refuse(ctx: *Context, profile_dir: []const u8, refusal: Refusal) PlanError {
    return switch (refusal.reason) {
        .no_active => if (refusal.detail) |detail|
            ctx.failFmt(error.NoActiveGeneration, profile_dir, "no generation is active: {s}", .{detail})
        else
            ctx.fail(error.NoActiveGeneration, profile_dir, "no generation is active"),
        .no_earlier => ctx.fail(error.NoEarlierGeneration, profile_dir, refusal.detail),
        .not_found => if (refusal.detail) |detail|
            ctx.failFmt(error.GenerationNotFound, profile_dir, "gen-{d} cannot be used: {s}", .{ refusal.generation, detail })
        else
            ctx.failFmt(error.GenerationNotFound, profile_dir, "gen-{d} does not exist", .{refusal.generation}),
    };
}

fn testEntry(number: u32, current: bool, base: ?u32, problem: ?[]const u8) history_mod.Entry {
    return .{ .number = number, .current = current, .created_at = 0, .packages = 0, .base = base, .changes = &.{}, .problem = problem };
}

fn testHistory(entries: []const history_mod.Entry) History {
    return .{ .arena = undefined, .entries = entries };
}

test "rollback goes back to the generation the active one was made from" {
    // gen-4 was made from gen-2 after a rollback; gen-3 was rolled back from.
    const entries = [_]history_mod.Entry{ testEntry(1, false, null, null), testEntry(2, false, 1, null), testEntry(3, false, 2, null), testEntry(4, true, 2, null) };
    const h = testHistory(&entries);
    try std.testing.expectEqualDeep(Choice{ .go = .{ .from = 4, .to = 2 } }, choose(&h, null));
    try std.testing.expectEqualDeep(Choice{ .go = .{ .from = 4, .to = 3 } }, choose(&h, 3));
    try std.testing.expectEqualDeep(Choice{ .go = .{ .from = 4, .to = 4 } }, choose(&h, 4));
}

test "rollback leaves an unreadable active generation for the newest readable older one" {
    const entries = [_]history_mod.Entry{ testEntry(1, false, null, null), testEntry(2, false, 1, null), testEntry(3, false, null, "unreadable"), testEntry(4, true, null, "its manifest is not valid") };
    const h = testHistory(&entries);
    try std.testing.expectEqualDeep(Choice{ .go = .{ .from = 4, .to = 2 } }, choose(&h, null));
}

test "rollback refuses with no active generation, no earlier one, or a missing one" {
    {
        const entries = [_]history_mod.Entry{ testEntry(1, false, null, null), testEntry(2, false, 1, null) };
        var h = testHistory(&entries);
        h.problem = "lost";
        try std.testing.expectEqualDeep(Choice{ .refused = .{ .reason = .no_active, .detail = "lost" } }, choose(&h, null));
    }
    {
        const h = testHistory(&.{});
        try std.testing.expectEqual(Refusal.Reason.no_active, choose(&h, null).refused.reason);
    }
    const entries = [_]history_mod.Entry{ testEntry(1, true, null, null), testEntry(2, false, 1, "its manifest is not valid") };
    const h = testHistory(&entries);
    try std.testing.expectEqual(Refusal.Reason.no_earlier, choose(&h, null).refused.reason);
    try std.testing.expectEqualDeep(Choice{ .refused = .{ .reason = .not_found, .detail = "its manifest is not valid", .generation = 2 } }, choose(&h, 2));
    try std.testing.expectEqualDeep(Choice{ .refused = .{ .reason = .not_found, .generation = 9 } }, choose(&h, 9));
}
