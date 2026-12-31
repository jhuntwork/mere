//! What bare `mere` shows: the root, its profiles and its repositories, from
//! what is already on disk. It only reads. It needs no network and takes no
//! store lock (only the shared lease every repository reader takes, which a
//! collector holds exclusively just long enough to delete a snapshot), and a
//! part it cannot read is reported as such, so it always has something to
//! show.

const std = @import("std");
const mere = @import("mere.zig");
const Context = mere.Context;
const errors = @import("errors.zig");
const generation = @import("generation.zig");
const path_mod = @import("path.zig");
const profile_layout = @import("profile_layout.zig");
const repo_sources = @import("repo_sources.zig");

/// A part that could be read, or why it could not be.
pub fn Part(comptime T: type) type {
    return union(enum) {
        read: T,
        /// Static text, or text in the orientation's arena.
        unreadable: []const u8,
    };
}

pub const Orientation = struct {
    /// Everything the orientation holds, itself included.
    arena: std.heap.ArenaAllocator,
    /// The time repository ages are measured from.
    now: u64,
    root: Root,

    pub fn destroy(self: *Orientation) void {
        var arena = self.arena;
        arena.deinit();
    }
};

pub const Root = union(enum) {
    /// <root>/mere/store does not exist.
    not_initialized,
    /// <root>/mere/store cannot be looked at; why.
    unreadable: []const u8,
    initialized: Initialized,
};

pub const Initialized = struct {
    system: Part(System),
    /// Named profiles, by name.
    profiles: Part([]const Profile),
    repositories: Part([]const Repository),
};

pub const System = struct {
    current: ?u32,
    generations: usize,
    /// How many packages the current generation holds; null without a
    /// current generation or when its manifest cannot be read.
    packages: ?usize,
};

pub const Profile = struct {
    name: []const u8,
    state: State,

    pub const State = union(enum) {
        /// The active generation; null for the single-root layout.
        published: ?u32,
        empty,
        broken,
        unreadable,
    };
};

pub const Repository = struct {
    name: []const u8,
    sync: Sync,

    pub const Sync = union(enum) {
        /// A local repository, read in place.
        local,
        /// When its metadata was last fetched.
        synced: u64,
        never_synced,
        /// The sync record could not be read.
        unknown,
    };
};

pub const Options = struct {
    /// The time to measure repository ages from, for tests.
    now: ?u64 = null,
};

/// Look at the root. Only running out of memory fails the call.
pub fn collect(ctx: *Context, options: Options) error{OutOfMemory}!*Orientation {
    var arena: std.heap.ArenaAllocator = .init(ctx.allocator);
    errdefer arena.deinit();
    const a = arena.allocator();
    const now = options.now orelse @as(u64, @intCast(std.Io.Clock.real.now(path_mod.currentIo()).toSeconds()));

    const store_root = try std.fs.path.join(a, &.{ ctx.root_path, "mere", "store" });
    const root: Root = if (std.Io.Dir.accessAbsolute(path_mod.currentIo(), store_root, .{})) .{ .initialized = .{
        .system = try system(ctx, a, store_root),
        .profiles = try profiles(ctx, a, store_root),
        .repositories = try repositories(ctx, a),
    } } else |err| switch (err) {
        error.FileNotFound => .not_initialized,
        else => .{ .unreadable = errors.getUserFriendlyMessage(err) },
    };

    const self = try a.create(Orientation);
    self.* = .{ .arena = undefined, .now = now, .root = root };
    self.arena = arena;
    return self;
}

/// The error's own text, with what the failed call recorded about it, as
/// `mere doctor` gives it: "invalid configuration: <details> (<path>)".
/// Every part forgets earlier records before its first call, so the record
/// is that call's.
fn reason(ctx: *Context, a: std.mem.Allocator, err: anyerror) error{OutOfMemory}![]const u8 {
    defer ctx.resetDiagnostics();
    const general = errors.getUserFriendlyMessage(err);
    const record = ctx.getDiagnosticContext();
    if (record.err != null and !record.explains(err)) return general;
    if (record.details) |d| {
        if (record.subject) |s| return a.print("{s}: {s} ({s})", .{ general, d, s });
        return a.print("{s}: {s}", .{ general, d });
    }
    if (record.subject) |s| return a.print("{s} ({s})", .{ general, s });
    return general;
}

fn system(ctx: *Context, a: std.mem.Allocator, store_root: []const u8) error{OutOfMemory}!Part(System) {
    ctx.resetDiagnostics();
    const profile_dir = try std.fs.path.join(a, &.{ ctx.root_path, "mere", "profiles", "system" });
    const current = generation.getCurrentGeneration(ctx, profile_dir) catch |err| return .{ .unreadable = try reason(ctx, a, err) };
    const generations = generation.listGenerations(ctx, store_root, profile_dir) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // `store init --no-defaults` makes it; a root without it has none.
        error.ProfilesNotFound => &[_]u32{},
        else => return .{ .unreadable = try reason(ctx, a, err) },
    };
    defer ctx.allocator.free(generations);
    const packages: ?usize = if (current) |n| blk: {
        const gen_dir = try a.print("{s}/gen-{d}", .{ profile_dir, n });
        var manifest = generation.readManifest(ctx, store_root, gen_dir) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            // Only the count is left out; `mere doctor` says what is wrong.
            else => {
                ctx.debug("system gen-{d}: manifest not read: {s}", .{ n, ctx.reasonFor(err) });
                ctx.resetDiagnostics();
                break :blk null;
            },
        };
        defer manifest.deinit();
        break :blk manifest.packages.items.len;
    } else null;
    return .{ .read = .{ .current = current, .generations = generations.len, .packages = packages } };
}

fn profiles(ctx: *Context, a: std.mem.Allocator, store_root: []const u8) error{OutOfMemory}!Part([]const Profile) {
    ctx.resetDiagnostics();
    const io = path_mod.currentIo();
    const profiles_dir = try std.fs.path.join(a, &.{ ctx.root_path, "mere", "profiles" });
    var dir = std.Io.Dir.openDirAbsolute(io, profiles_dir, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return .{ .read = &.{} },
        else => return .{ .unreadable = try reason(ctx, a, err) },
    };
    defer dir.close(io);

    var names: std.ArrayList([]const u8) = .empty;
    var iter = dir.iterate();
    while (iter.next(io) catch |err| return .{ .unreadable = try reason(ctx, a, err) }) |entry| {
        if (entry.kind != .directory or std.mem.eql(u8, entry.name, "system")) continue;
        try names.append(a, try a.dupe(u8, entry.name));
    }
    std.mem.sort([]const u8, names.items, {}, lessThan);

    const list = try a.alloc(Profile, names.items.len);
    const prior_record = ctx.diagnostic_context;
    for (names.items, list) |name, *profile| {
        const profile_dir = try std.fs.path.join(a, &.{ profiles_dir, name });
        // Unlocked: a profile caught mid-change may read as broken, which
        // `mere profile list` then settles.
        const summary = profile_layout.summarizeUnlocked(ctx, store_root, profile_dir) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.PermissionDenied, error.FileSystem => {
                profile.* = .{ .name = name, .state = .unreadable };
                // `mere profile list` says why.
                ctx.diagnostic_context = prior_record;
                continue;
            },
        };
        profile.* = .{ .name = name, .state = switch (summary.active) {
            .none => .empty,
            .realization => |r| .{ .published = r.generation },
            .broken => .broken,
        } };
    }
    return .{ .read = list };
}

fn lessThan(_: void, lhs: []const u8, rhs: []const u8) bool {
    return std.mem.lessThan(u8, lhs, rhs);
}

fn repositories(ctx: *Context, a: std.mem.Allocator) error{OutOfMemory}!Part([]const Repository) {
    ctx.resetDiagnostics();
    const cfg = ctx.getConfig() catch |err| return .{ .unreadable = try reason(ctx, a, err) };
    var caches = repo_sources.createCaches(ctx, cfg) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .unreadable = try reason(ctx, a, err) },
    };
    defer {
        for (caches.items) |cache| {
            cache.deinit();
            ctx.allocator.destroy(cache);
        }
        caches.deinit(ctx.allocator);
    }

    const list = try a.alloc(Repository, caches.items.len);
    for (caches.items, list) |cache, *repo| {
        // The copy this user would read: their own, for a user who does
        // not own the root, when it is the newer.
        const sync: Repository.Sync = if (cache.is_local) .local else if (cache.newestSyncedAt()) |at|
            (if (at) |t| .{ .synced = t } else .never_synced)
        else |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            // Only the age is left out; `mere doctor` says what is wrong.
            else => blk: {
                ctx.debug("repository {s}: sync record not read: {s}", .{ cache.name, @errorName(err) });
                ctx.resetDiagnostics();
                break :blk .unknown;
            },
        };
        repo.* = .{ .name = try a.dupe(u8, cache.name), .sync = sync };
    }
    return .{ .read = list };
}

const testing = std.testing;
const helpers = @import("test_helpers.zig");

test "an uninitialized root says so and reads nothing else" {
    var env = try helpers.createTestEnv();
    defer {
        env.cleanup();
        testing.allocator.destroy(env);
    }
    const o = try collect(&env.ctx, .{ .now = 0 });
    defer o.destroy();
    try testing.expect(o.root == .not_initialized);
}

test "an initialized root without defaults has an empty system profile and no repositories" {
    var env = try helpers.createTestEnv();
    defer {
        env.cleanup();
        testing.allocator.destroy(env);
    }
    const io = path_mod.currentIo();
    try env.tmp.dir.createDirPath(io, "mere/store");
    try env.tmp.dir.createDirPath(io, "mere/profiles/system");

    const o = try collect(&env.ctx, .{ .now = 0 });
    defer o.destroy();
    const init = o.root.initialized;
    try testing.expectEqual(@as(?u32, null), init.system.read.current);
    try testing.expectEqual(@as(usize, 0), init.system.read.generations);
    try testing.expectEqual(@as(?usize, null), init.system.read.packages);
    try testing.expectEqual(@as(usize, 0), init.profiles.read.len);
    try testing.expectEqual(@as(usize, 0), init.repositories.read.len);
}

test "named profiles are listed by name, each with its state, without the system profile" {
    var env = try helpers.createTestEnv();
    defer {
        env.cleanup();
        testing.allocator.destroy(env);
    }
    const io = path_mod.currentIo();
    try env.tmp.dir.createDirPath(io, "mere/store");
    try env.tmp.dir.createDirPath(io, "mere/profiles/system");
    try env.tmp.dir.createDirPath(io, "mere/profiles/zeta");
    try env.tmp.dir.createDirPath(io, "mere/profiles/alpha");
    // A file beside them is not a profile.
    try env.tmp.dir.writeFile(io, .{ .sub_path = "mere/profiles/stray", .data = "" });

    const o = try collect(&env.ctx, .{ .now = 0 });
    defer o.destroy();
    const list = o.root.initialized.profiles.read;
    try testing.expectEqual(@as(usize, 2), list.len);
    try testing.expectEqualStrings("alpha", list[0].name);
    try testing.expect(list[0].state == .empty);
    try testing.expectEqualStrings("zeta", list[1].name);
}

test "a configuration that does not parse leaves the repositories unreadable, not the rest" {
    var env = try helpers.createTestEnv();
    defer {
        env.cleanup();
        testing.allocator.destroy(env);
    }
    const io = path_mod.currentIo();
    try env.tmp.dir.createDirPath(io, "mere/store");
    try env.tmp.dir.createDirPath(io, "mere/profiles/system");
    try env.tmp.dir.writeFile(io, .{ .sub_path = "mere/config.kdl", .data = "repo \"main\" {\n" });

    const o = try collect(&env.ctx, .{ .now = 0 });
    defer o.destroy();
    const init = o.root.initialized;
    try testing.expect(init.repositories == .unreadable);
    try testing.expect(init.system == .read);
    try testing.expect(init.profiles == .read);
}

test "a profiles directory that cannot be read is reported, and the rest is still read" {
    // Root reads it anyway.
    if (std.os.linux.geteuid() == 0) return error.SkipZigTest;
    var env = try helpers.createTestEnv();
    defer {
        env.cleanup();
        testing.allocator.destroy(env);
    }
    const io = path_mod.currentIo();
    try env.tmp.dir.createDirPath(io, "mere/store");
    try env.tmp.dir.createDirPath(io, "mere/profiles/system");
    var profiles_dir = try env.tmp.dir.openDir(io, "mere/profiles", .{});
    defer profiles_dir.close(io);
    try profiles_dir.setPermissions(io, .fromMode(0));
    defer profiles_dir.setPermissions(io, .fromMode(0o755)) catch {};

    const o = try collect(&env.ctx, .{ .now = 0 });
    defer o.destroy();
    const init = o.root.initialized;
    try testing.expect(init.profiles == .unreadable);
    try testing.expect(init.profiles.unreadable.len > 0);
    // The system profile lives inside it.
    try testing.expect(init.system == .unreadable);
    try testing.expect(init.repositories == .read);
}

test "a remote repository never synced says so" {
    var env = try helpers.createTestEnv();
    defer {
        env.cleanup();
        testing.allocator.destroy(env);
    }
    const io = path_mod.currentIo();
    try env.tmp.dir.createDirPath(io, "mere/store");
    try env.tmp.dir.createDirPath(io, "mere/profiles/system");
    try env.tmp.dir.writeFile(io, .{ .sub_path = "mere/config.kdl", .data =
        \\repo "main" {
        \\    url "https://repo.invalid/main"
        \\    trusted-fingerprints "0000000000000000000000000000000000000000000000000000000000000000"
        \\}
        \\
    });

    const o = try collect(&env.ctx, .{ .now = 0 });
    defer o.destroy();
    const repos = o.root.initialized.repositories.read;
    try testing.expectEqual(@as(usize, 1), repos.len);
    try testing.expectEqualStrings("main", repos[0].name);
    try testing.expect(repos[0].sync == .never_synced);
}
