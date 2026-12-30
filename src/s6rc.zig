/// s6-rc integration for service management.
///
/// Delegates to s6-rc repo commands for prescription management,
/// compilation, and live database installation.
///
/// Stores (source definition directories) are registered with the
/// repository via s6-rc-repo-init; the repo commands handle merging,
/// compilation, and conflict detection internally.
///
/// If the init system changes, this module is replaced.
const std = @import("std");
const mere = @import("mere.zig");
const path_mod = @import("path.zig");

fn io() std.Io {
    return path_mod.currentIo();
}

pub const paths = struct {
    pub const pkg_sources = "/usr/share/s6-rc/sources";
    pub const admin_sources = "/etc/s6-rc/sources";
    pub const repository = "/var/lib/s6-rc/repository";
    pub const live_dir = "/run/s6-rc";
    pub const log_root = "/var/log";
};

// ── Repo commands ─────────────────────────────────────────────────

/// Ensure the repository exists and its store list is current.
/// Creates the repo if missing, updates stores if it already exists.
pub fn ensureRepo(ctx: *mere.Context) !void {
    const allocator = ctx.allocator;
    const exists = blk: {
        const result = run(allocator, &.{ "s6-rc-repo-list", "-r", paths.repository }) catch break :blk false;
        defer allocator.free(result.stdout);
        defer allocator.free(result.stderr);
        break :blk result.term == .exited and result.term.exited == 0;
    };
    if (!exists) return try initRepo(ctx);
    // Repo exists — ensure store list is up to date.
    try updateStores(ctx);
}

fn initRepo(ctx: *mere.Context) !void {
    try exec(ctx, &.{ "s6-rc-repo-init", "-r", paths.repository, paths.pkg_sources, paths.admin_sources });
    try exec(ctx, &.{ "s6-rc-set-new", "-r", paths.repository, "current" });
}

fn updateStores(ctx: *mere.Context) !void {
    try exec(ctx, &.{ "s6-rc-repo-init", "-U", "-r", paths.repository, paths.pkg_sources, paths.admin_sources });
}

pub fn repoSync(ctx: *mere.Context) !void {
    try exec(ctx, &.{ "s6-rc-repo-sync", "-r", paths.repository });
}

pub fn setChange(ctx: *mere.Context, rx: []const u8, service: []const u8) !void {
    try exec(ctx, &.{ "s6-rc-set-change", "-I", "pull", "-r", paths.repository, "current", rx, service });
}

pub fn setCommit(ctx: *mere.Context) !void {
    try exec(ctx, &.{ "s6-rc-set-commit", "-r", paths.repository, "current" });
}

pub fn setInstall(ctx: *mere.Context) !void {
    try exec(ctx, &.{ "s6-rc-set-install", "-r", paths.repository, "-l", paths.live_dir, "current" });
}

/// Bring the live database up to date with the service sources. Start and
/// stop call it first. Committing and installing are tried even when
/// updating the store list or syncing fails, since they can still bring in
/// changes; installing follows only a commit that worked. The first failure
/// is returned, with the record that explains it: each later step that
/// fails records itself over it.
pub fn ensureInstalled(ctx: *mere.Context) !void {
    const repo = ensureRepo(ctx);
    const repo_record = ctx.diagnostic_context;
    const sync = repoSync(ctx);
    const sync_record = ctx.diagnostic_context;
    const installed = commitAndInstall(ctx);
    if (repo) |_| {} else |err| {
        ctx.diagnostic_context = repo_record;
        return err;
    }
    if (sync) |_| {} else |err| {
        ctx.diagnostic_context = sync_record;
        return err;
    }
    try installed;
}

fn commitAndInstall(ctx: *mere.Context) !void {
    try setCommit(ctx);
    try setInstall(ctx);
}

/// Start a service now, from the live database as it is: call
/// `ensureInstalled` first to bring it up to date.
pub fn startService(ctx: *mere.Context, name: []const u8) !void {
    try exec(ctx, &.{ "s6-rc", "-l", paths.live_dir, "-u", "change", name });
}

/// Stop a service now, from the live database as it is: call
/// `ensureInstalled` first to bring it up to date.
pub fn stopService(ctx: *mere.Context, name: []const u8) !void {
    try exec(ctx, &.{ "s6-rc", "-l", paths.live_dir, "-d", "change", name });
}

/// Send SIGHUP to a running longrun service.
pub fn reloadService(ctx: *mere.Context, name: []const u8) !void {
    const svc_path = try ctx.allocator.print("/run/service/{s}", .{name});
    defer ctx.allocator.free(svc_path);
    try exec(ctx, &.{ "s6-svc", "-h", svc_path });
}

pub const ScanError = error{ OutOfMemory, PermissionDenied, FileSystem };

/// Scan source paths and return all available service names (excludes log
/// services and s6rc internals). A source directory that does not exist holds
/// no services; one that cannot be read fails the scan, since leaving its
/// services out would misreport them.
pub fn scanSourceNames(ctx: *mere.Context) ScanError![]const []const u8 {
    const allocator = ctx.allocator;
    var names = std.StringHashMap(void).init(allocator);
    // The keys are returned to the caller; only the map's own storage is
    // released on success. On failure the keys go too.
    defer names.deinit();
    errdefer {
        var keys = names.keyIterator();
        while (keys.next()) |key| allocator.free(key.*);
    }

    try scanNamesFromPath(ctx, pkgSources(), &names);
    try scanNamesFromPath(ctx, adminSources(), &names);

    var list = try std.ArrayList([]const u8).initCapacity(allocator, names.count());
    errdefer list.deinit(allocator);
    var it = names.keyIterator();
    while (it.next()) |key| list.appendAssumeCapacity(key.*);
    return list.toOwnedSlice(allocator);
}

fn scanNamesFromPath(ctx: *mere.Context, base: []const u8, names: *std.StringHashMap(void)) ScanError!void {
    const allocator = ctx.allocator;
    var dir = std.Io.Dir.cwd().openDir(io(), base, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return scanFailure(ctx, err, base),
    };
    defer dir.close(io());
    var iter = dir.iterate();
    while (iter.next(io()) catch |err| return scanFailure(ctx, err, base)) |entry| {
        if (entry.name[0] == '.') continue;
        if (entry.kind != .directory) continue;
        if (std.mem.endsWith(u8, entry.name, "-log")) continue;
        if (std.mem.startsWith(u8, entry.name, "s6rc-")) continue;
        // A name present in both directories (an administrator override) is
        // already recorded; recording it again would leak the second copy.
        if (names.contains(entry.name)) continue;
        const name = try allocator.dupe(u8, entry.name);
        errdefer allocator.free(name);
        try names.put(name, {});
    }
}

fn scanFailure(ctx: *mere.Context, err: anyerror, dir: []const u8) ScanError {
    const mapped: ScanError = switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.AccessDenied, error.PermissionDenied => error.PermissionDenied,
        else => error.FileSystem,
    };
    return ctx.failFmt(mapped, dir, "could not read the service definitions here ({s})", .{@errorName(err)});
}

// ── Helpers ───────────────────────────────────────────────────────

/// Run an s6 command. A failure is recorded against the command, and the
/// command's own message, if it gave one, is passed on.
fn exec(ctx: *mere.Context, argv: []const []const u8) !void {
    const allocator = ctx.allocator;
    const result = run(allocator, argv) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return ctx.failFmt(error.ProcessFailed, argv[0], "could not run it ({s})", .{@errorName(err)});
    };
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    if (result.term != .exited or result.term.exited != 0) {
        if (result.stderr.len > 0) {
            const stderr = std.Io.File.stderr();
            var buf: [4096]u8 = undefined;
            var writer = stderr.writerStreaming(io(), &buf);
            ctx.ignore(writer.interface.writeAll(result.stderr), "passing an s6 command's message on to stderr");
            ctx.ignore(writer.interface.flush(), "passing an s6 command's message on to stderr");
        }
        return switch (result.term) {
            .exited => |code| ctx.failFmt(error.ProcessFailed, argv[0], "exited with status {d}", .{code}),
            else => ctx.fail(error.ProcessFailed, argv[0], "did not exit normally"),
        };
    }
}

/// Runs a command and returns its result. Replaced in tests so s6 commands can
/// be faked without an s6 installation.
pub const Runner = *const fn (std.mem.Allocator, []const []const u8) anyerror!std.process.RunResult;

var runner: Runner = defaultRunner;

fn defaultRunner(allocator: std.mem.Allocator, argv: []const []const u8) anyerror!std.process.RunResult {
    return std.process.run(allocator, io(), .{ .argv = argv });
}

/// Test hook: route every s6 command through `replacement`. Pass null to restore.
pub fn setRunnerForTest(replacement: ?Runner) void {
    runner = replacement orelse defaultRunner;
}

pub fn run(allocator: std.mem.Allocator, argv: []const []const u8) !std.process.RunResult {
    return runner(allocator, argv);
}

var source_dirs_override: ?struct { pkg: []const u8, admin: []const u8 } = null;

fn pkgSources() []const u8 {
    return if (source_dirs_override) |dirs| dirs.pkg else paths.pkg_sources;
}

fn adminSources() []const u8 {
    return if (source_dirs_override) |dirs| dirs.admin else paths.admin_sources;
}

/// Test hook: scan `pkg` and `admin` instead of the system directories.
pub fn setSourceDirsForTest(pkg: ?[]const u8, admin: ?[]const u8) void {
    source_dirs_override = if (pkg != null and admin != null) .{ .pkg = pkg.?, .admin = admin.? } else null;
}
