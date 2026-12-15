// Finding a named profile's active realization (spec §15.3.1).
//
// A named profile is read in one of two layouts: generational (`gen-N/`
// directories and a `current` symlink) or the older single-root layout
// (one `root/` directory). Every reader finds the realization to use by
// the same ordered rules, so a profile reads the same way to every command
// and to GC, whatever layout it is in and wherever a conversion or a first
// publish was interrupted.
//
// The profile's own entries (`current`, `root`, `gen-N`) are examined
// without following symbolic links: a profile directory can be written by
// its user, and a link where a directory is expected is never trusted.

const std = @import("std");
const generation = @import("generation.zig");
const path = @import("path.zig");
const Context = @import("mere.zig").Context;
const errors = @import("errors.zig");

pub const ROOT_NAME = "root";

const Std = errors.StandardErrors;
pub const Error = Std.OutOfMemory || Std.FileSystem || Std.PermissionDenied;

/// Which rule of §15.3.1 selected a realization.
pub const Rule = enum {
    /// 1: `current` names a generation.
    current,
    /// 2: a real `root/` directory, the single-root layout.
    single_root,
    /// 3: the highest-numbered generation lacks the `generation`
    /// property: a `root/` renamed by an interrupted conversion.
    interrupted_conversion,
    /// 4: the only generation: a first publish interrupted before
    /// `current`, or a `current` lost while naming it.
    only_generation,
};

pub const Broken = enum {
    /// `current` exists but is not a symlink to a `gen-<digits>` directory.
    invalid_current,
    /// Generations exist but no rule selects one: `current` was lost.
    lost_current,

    pub fn describe(self: Broken) []const u8 {
        return switch (self) {
            .invalid_current => "its 'current' is not a link to a generation directory",
            .lost_current => "it has generations but no 'current'",
        };
    }
};

pub const Active = union(enum) {
    /// Nothing installed: no `current`, no `root/`, no generations.
    none,
    realization: Realization,
    broken: Broken,
};

pub const Realization = struct {
    rule: Rule,
    /// The generation number; null for a single-root realization.
    generation: ?u32,

    /// The realization directory's path. Caller frees.
    pub fn dirPath(self: Realization, allocator: std.mem.Allocator, profile_dir: []const u8) Error![]u8 {
        if (self.generation) |n| {
            return allocator.print("{s}/" ++ generation.GENERATION_PREFIX ++ "{d}", .{ profile_dir, n }) catch error.OutOfMemory;
        }
        return std.fs.path.join(allocator, &.{ profile_dir, ROOT_NAME }) catch error.OutOfMemory;
    }
};

/// Parse a generation directory name: exactly `gen-` followed by decimal
/// digits that fit a u32, written as `gen-N` writes them, without leading
/// zeros, so the name parsed is the name `dirPath` rebuilds.
/// `gen-3.staging`, `gen-+3`, `gen-03` and `gen-` do not match.
pub fn parseGenerationName(name: []const u8) ?u32 {
    if (!std.mem.startsWith(u8, name, generation.GENERATION_PREFIX)) return null;
    const digits = name[generation.GENERATION_PREFIX.len..];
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

/// Find the active realization of the named profile at `profile_dir`.
///
/// A broken result read without the store lock may be a conversion or a
/// change observed midway, so it is read again under the lock when the
/// lock can be taken (§15.3.1).
pub fn resolve(ctx: *Context, store_root: []const u8, profile_dir: []const u8) Error!Active {
    const first = try resolveUnlocked(ctx.allocator, store_root, profile_dir);
    if (first != .broken or ctx.store_lock_depth > 0) return first;
    ctx.acquireStoreLock() catch return first;
    defer ctx.releaseStoreLock();
    return resolveUnlocked(ctx.allocator, store_root, profile_dir);
}

/// The active realization of a named profile, or null when nothing is
/// installed. A broken profile fails with InvalidInput and a record that
/// names the profile and why it cannot be read.
pub fn activeRealization(ctx: *Context, store_root: []const u8, profile_dir: []const u8) (Error || error{InvalidInput})!?Realization {
    const active = resolve(ctx, store_root, profile_dir) catch |err|
        return ctx.fail(err, profile_dir, "failed to read profile layout");
    switch (active) {
        .none => return null,
        .realization => |r| return r,
        .broken => |why| return ctx.failFmt(error.InvalidInput, profile_dir, "profile is broken: {s}", .{why.describe()}),
    }
}

/// The active realization's directory, or null when nothing is installed;
/// as activeRealization. Caller frees.
pub fn activeDir(ctx: *Context, store_root: []const u8, profile_dir: []const u8) (Error || error{InvalidInput})!?[]u8 {
    const realization = try activeRealization(ctx, store_root, profile_dir) orelse return null;
    return try realization.dirPath(ctx.allocator, profile_dir);
}

/// The rules of §15.3.1, applied once with no lock taken.
pub fn resolveUnlocked(allocator: std.mem.Allocator, store_root: []const u8, profile_dir: []const u8) Error!Active {
    const io = path.currentIo();
    var dir = std.Io.Dir.openDirAbsolute(io, profile_dir, .{ .iterate = true, .follow_symlinks = false }) catch |err| return switch (err) {
        error.FileNotFound => .none,
        error.AccessDenied, error.PermissionDenied => error.PermissionDenied,
        else => error.FileSystem,
    };
    defer dir.close(io);

    // Rule 1: `current`.
    if (try entryKind(dir, generation.CURRENT_SYMLINK)) |kind| {
        if (kind != .sym_link) return .{ .broken = .invalid_current };
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const len = dir.readLink(io, generation.CURRENT_SYMLINK, &buf) catch |err| return mapFsError(err);
        const number = parseGenerationName(buf[0..len]) orelse return .{ .broken = .invalid_current };
        if (try entryKind(dir, buf[0..len]) != .directory) return .{ .broken = .invalid_current };
        return .{ .realization = .{ .rule = .current, .generation = number } };
    }

    // Rule 2: a real `root/` directory. A `root` symlink is the
    // compatibility link for older releases, never a realization.
    if (try entryKind(dir, ROOT_NAME) == .directory) {
        return .{ .realization = .{ .rule = .single_root, .generation = null } };
    }

    // Rules 3 to 5 look at the generations.
    var count: usize = 0;
    var highest: u32 = 0;
    var iter = dir.iterate();
    while (iter.next(io) catch |err| return mapFsError(err)) |entry| {
        if (entry.kind != .directory) continue;
        const number = parseGenerationName(entry.name) orelse continue;
        count += 1;
        highest = @max(highest, number);
    }
    if (count == 0) return .none;

    // Rule 3: the highest-numbered generation has no `generation` property.
    const highest_dir = allocator.print("{s}/" ++ generation.GENERATION_PREFIX ++ "{d}", .{ profile_dir, highest }) catch return error.OutOfMemory;
    defer allocator.free(highest_dir);
    if (generation.readManifest(allocator, store_root, highest_dir)) |manifest| {
        var owned = manifest;
        defer owned.deinit();
        if (owned.generation == null) {
            return .{ .realization = .{ .rule = .interrupted_conversion, .generation = highest } };
        }
    } else |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.PermissionDenied => return error.PermissionDenied,
        // An unreadable manifest selects nothing by rule 3; rule 4 does
        // not depend on it, and readers report the manifest themselves.
        else => {},
    }

    // Rule 4: the only generation.
    if (count == 1) return .{ .realization = .{ .rule = .only_generation, .generation = highest } };

    // Rule 5: generations that no rule selects.
    return .{ .broken = .lost_current };
}

/// The kind of the entry `name` in `dir`, not following a symlink, or null
/// when there is none.
fn entryKind(dir: std.Io.Dir, name: []const u8) Error!?std.Io.File.Kind {
    const stat = dir.statFile(path.currentIo(), name, .{ .follow_symlinks = false }) catch |err| return switch (err) {
        error.FileNotFound, error.NotDir => null,
        else => mapFsError(err),
    };
    return stat.kind;
}

fn mapFsError(err: anyerror) Error {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.AccessDenied, error.PermissionDenied => error.PermissionDenied,
        else => error.FileSystem,
    };
}

const testing = std.testing;
const th = @import("test_helpers.zig");

const Fixture = struct {
    env: *th.TestEnv,
    store_root: []u8,
    profile_dir: []u8,

    fn init() !Fixture {
        const env = try th.createTestEnv();
        errdefer {
            env.cleanup();
            testing.allocator.destroy(env);
        }
        const a = env.ctx.allocator;
        const store_root = try std.fs.path.join(a, &.{ env.path, "mere", "store" });
        errdefer a.free(store_root);
        const profile_dir = try std.fs.path.join(a, &.{ env.path, "mere", "profiles", "dev" });
        errdefer a.free(profile_dir);
        try path.ensureDirExists(store_root);
        try path.ensureDirExists(profile_dir);
        return .{ .env = env, .store_root = store_root, .profile_dir = profile_dir };
    }

    fn deinit(self: *Fixture) void {
        const a = self.env.ctx.allocator;
        a.free(self.store_root);
        a.free(self.profile_dir);
        self.env.cleanup();
        testing.allocator.destroy(self.env);
    }

    /// Make `name` a realization directory whose manifest carries
    /// `generation_number`, or none.
    fn realization(self: *Fixture, name: []const u8, generation_number: ?u32) !void {
        const a = self.env.ctx.allocator;
        const dir_path = try std.fs.path.join(a, &.{ self.profile_dir, name });
        defer a.free(dir_path);
        try path.ensureDirExists(dir_path);
        var manifest = generation.GenerationManifest.initRoot(a);
        defer manifest.deinit();
        manifest.generation = generation_number;
        try generation.writeManifest(&self.env.ctx, dir_path, &manifest);
    }

    fn link(self: *Fixture, name: []const u8, target: []const u8) !void {
        const io = path.currentIo();
        var dir = try std.Io.Dir.openDirAbsolute(io, self.profile_dir, .{});
        defer dir.close(io);
        try dir.symLink(io, target, name, .{});
    }

    fn resolve(self: *Fixture) !Active {
        return resolveUnlocked(self.env.ctx.allocator, self.store_root, self.profile_dir);
    }
};

fn expectRealization(active: Active, rule: Rule, number: ?u32) !void {
    try testing.expect(active == .realization);
    try testing.expectEqual(rule, active.realization.rule);
    try testing.expectEqual(number, active.realization.generation);
}

test "parseGenerationName accepts only gen-<digits>" {
    try testing.expectEqual(@as(?u32, 3), parseGenerationName("gen-3"));
    try testing.expectEqual(@as(?u32, 12), parseGenerationName("gen-12"));
    try testing.expectEqual(@as(?u32, null), parseGenerationName("gen-3.staging"));
    try testing.expectEqual(@as(?u32, null), parseGenerationName("gen-+3"));
    try testing.expectEqual(@as(?u32, null), parseGenerationName("gen-1_0"));
    try testing.expectEqual(@as(?u32, null), parseGenerationName("gen-01"));
    try testing.expectEqual(@as(?u32, null), parseGenerationName("gen-00"));
    try testing.expectEqual(@as(?u32, 0), parseGenerationName("gen-0"));
    try testing.expectEqual(@as(?u32, null), parseGenerationName("gen-"));
    try testing.expectEqual(@as(?u32, null), parseGenerationName("root"));
    try testing.expectEqual(@as(?u32, null), parseGenerationName("gen-99999999999"));
}

test "a missing or empty profile has nothing installed" {
    var f = try Fixture.init();
    defer f.deinit();
    try testing.expect((try f.resolve()) == .none);
    const a = f.env.ctx.allocator;
    const missing = try std.fs.path.join(a, &.{ f.env.path, "mere", "profiles", "absent" });
    defer a.free(missing);
    try testing.expect((try resolveUnlocked(a, f.store_root, missing)) == .none);
}

test "rule 1: current names the realization, and root beside it is ignored" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.realization("gen-1", 1);
    try f.realization("gen-2", 2);
    try f.realization("root", null);
    try f.link("current", "gen-1");
    try expectRealization(try f.resolve(), .current, 1);
}

test "rule 1: a current that is not a link to a generation directory is broken" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.realization("gen-1", 1);
    try f.link("gen-2", "gen-1");
    try f.link("current", "gen-2");
    try testing.expectEqual(Active{ .broken = .invalid_current }, try f.resolve());
}

test "rule 1: a current outside the profile is broken" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.realization("gen-1", 1);
    try f.link("current", "/tmp");
    try testing.expectEqual(Active{ .broken = .invalid_current }, try f.resolve());
}

test "rule 2: a real root directory is the single-root layout" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.realization("root", null);
    const active = try f.resolve();
    try expectRealization(active, .single_root, null);
    const a = f.env.ctx.allocator;
    const dir_path = try active.realization.dirPath(a, f.profile_dir);
    defer a.free(dir_path);
    try testing.expect(std.mem.endsWith(u8, dir_path, "/dev/root"));
}

test "rule 2: a root symlink is never a realization" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.realization("gen-1", 1);
    try f.link("root", "gen-1");
    // Not rule 2; rule 4 then selects the only generation.
    try expectRealization(try f.resolve(), .only_generation, 1);
}

test "rule 3: an interrupted conversion's generation is selected when highest" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.realization("gen-1", 1);
    try f.realization("gen-2", null);
    try expectRealization(try f.resolve(), .interrupted_conversion, 2);
}

test "rule 3 does not apply below a higher generation" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.realization("gen-1", null);
    try f.realization("gen-2", 2);
    try testing.expectEqual(Active{ .broken = .lost_current }, try f.resolve());
}

test "rule 4: the only generation, from an interrupted first publish" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.realization("gen-1", 1);
    try f.realization("gen-2.staging", 2);
    try expectRealization(try f.resolve(), .only_generation, 1);
}

test "resolve reads a broken profile again under the store lock and releases it" {
    var f = try Fixture.init();
    defer f.deinit();
    const ctx = &f.env.ctx;
    try f.link("current", "elsewhere");

    try testing.expectEqual(@as(u32, 0), ctx.store_lock_depth);
    try testing.expectEqual(Active{ .broken = .invalid_current }, try resolve(ctx, f.store_root, f.profile_dir));
    try testing.expectEqual(@as(u32, 0), ctx.store_lock_depth);

    // With the lock already held, the first reading is final and the
    // lock is left as it was.
    try ctx.acquireStoreLock();
    defer ctx.releaseStoreLock();
    try testing.expectEqual(Active{ .broken = .invalid_current }, try resolve(ctx, f.store_root, f.profile_dir));
    try testing.expectEqual(@as(u32, 1), ctx.store_lock_depth);
}

test "activeRealization fails on a broken profile with a record naming why" {
    var f = try Fixture.init();
    defer f.deinit();
    const ctx = &f.env.ctx;
    try f.realization("gen-1", 1);
    try f.realization("gen-2", 2);

    try testing.expectError(error.InvalidInput, activeRealization(ctx, f.store_root, f.profile_dir));
    const record = ctx.getDiagnosticContext();
    try testing.expectEqualStrings(f.profile_dir, record.subject.?);
    try testing.expectEqualStrings("profile is broken: it has generations but no 'current'", record.details.?);
}

test "rule 5: generations no rule selects are broken" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.realization("gen-1", 1);
    try f.realization("gen-2", 2);
    try testing.expectEqual(Active{ .broken = .lost_current }, try f.resolve());
}
