/// dinit integration for service management.
///
/// Delegates to dinitctl for lifecycle operations. Unlike s6-rc, dinit
/// has no separate compile / prescription / live-database step —
/// service files under `/etc/dinit.d/` and `/usr/share/dinit.d/` are
/// read directly by the running dinit instance.
///
/// If the init system changes, this module is replaced.
const std = @import("std");
const builtin = @import("builtin");
const mere = @import("mere.zig");
const path_mod = @import("path.zig");
const LogTarget = @import("meta.zig").LogTarget;
const Readiness = @import("meta.zig").Readiness;

fn io() std.Io {
    return path_mod.currentIo();
}

/// Directories searched for service definitions. Production always uses
/// `paths`; tests point these at a temporary tree.
var source_dirs_override: ?struct { pkg: []const u8, admin: []const u8 } = null;

fn pkgSources() []const u8 {
    return if (source_dirs_override) |dirs| dirs.pkg else paths.pkg_sources;
}

fn adminSources() []const u8 {
    return if (source_dirs_override) |dirs| dirs.admin else paths.admin_sources;
}

/// Test hook: search `pkg` and `admin` instead of the system directories.
/// Pass null for both to restore the defaults.
pub fn setSourceDirsForTest(pkg: ?[]const u8, admin: ?[]const u8) void {
    source_dirs_override = if (pkg != null and admin != null) .{ .pkg = pkg.?, .admin = admin.? } else null;
}

pub const paths = struct {
    pub const pkg_sources = "/usr/share/dinit.d";
    pub const admin_sources = "/etc/dinit.d";
    pub const boot_bundle = "boot";
    pub const log_root = "/var/log";
};

// ── Lifecycle commands ────────────────────────────────────────────

/// Start a service now via dinitctl.
pub fn startService(ctx: *mere.Context, name: []const u8) !void {
    // Refresh the description only for a service that is stopped. A service
    // that is starting, stopping or already started is left to dinit: reload
    // is not valid mid-transition and would block a start that is a no-op.
    if (try isStopped(ctx.allocator, name)) try execStep(ctx, "reload", &.{ "dinitctl", "reload", name });
    try execStep(ctx, "start", &.{ "dinitctl", "start", name });
}

/// True only when dinit reports the service as loaded and stopped. A service
/// dinit has not loaded, or a state mere does not recognise, is not "stopped":
/// start then proceeds without a reload and dinit loads the fresh definition.
fn isStopped(allocator: std.mem.Allocator, name: []const u8) !bool {
    const content = checkedOutput(allocator, &.{ "dinitctl", "status", name }) catch return false;
    defer allocator.free(content);
    var lines = std.mem.splitScalar(u8, content, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (!std.mem.startsWith(u8, trimmed, "State:")) continue;
        var fields = std.mem.tokenizeAny(u8, trimmed[6..], " \t");
        const state = fields.next() orelse return false;
        return std.ascii.eqlIgnoreCase(state, "stopped");
    }
    return false;
}

/// Stop a service now via dinitctl.
pub fn stopService(ctx: *mere.Context, name: []const u8) !void {
    try exec(ctx, &.{ "dinitctl", "stop", name });
}

/// Restart a running service via dinitctl.
pub fn restartService(ctx: *mere.Context, name: []const u8) !void {
    // Refresh first: native restart otherwise reuses the cached command.
    // Dinit validates compatible live changes without dropping dependents.
    try execStep(ctx, "reload", &.{ "dinitctl", "reload", name });
    try execStep(ctx, "restart", &.{ "dinitctl", "restart", name });
}

/// Signal the running process to reload its configuration without restarting.
pub fn reloadService(ctx: *mere.Context, name: []const u8) !void {
    try exec(ctx, &.{ "dinitctl", "signal", "HUP", name });
}

/// Add a service to the boot bundle without changing its live state.
pub fn enableService(ctx: *mere.Context, name: []const u8) !void {
    try exec(ctx, &.{ "dinitctl", "--offline", "-d", adminSources(), "-d", pkgSources(), "enable", "--from", paths.boot_bundle, name });
}

/// Remove a service from the boot bundle without changing its live state.
pub fn disableService(ctx: *mere.Context, name: []const u8) !void {
    try exec(ctx, &.{ "dinitctl", "--offline", "-d", adminSources(), "-d", pkgSources(), "disable", "--from", paths.boot_bundle, name });
}

pub const ScanError = error{ OutOfMemory, PermissionDenied, FileSystem };

/// Scan source paths and return every available service name. A source
/// directory that does not exist holds no services; one that cannot be read
/// fails the scan, since leaving its services out would misreport them.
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
        if (entry.kind != .file) continue;
        if (std.mem.eql(u8, entry.name, paths.boot_bundle)) continue;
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

/// Read the configured service type from native dinit source files. A
/// service with no source file is `FileNotFound`.
pub fn serviceKind(allocator: std.mem.Allocator, name: []const u8) !enum { daemon, oneshot } {
    const source = try findSourcePath(allocator, name);
    defer if (source) |path| allocator.free(path);
    const path_name = source orelse return error.FileNotFound;
    const content = try std.Io.Dir.cwd().readFileAlloc(io(), path_name, allocator, .limited(1024 * 1024));
    defer allocator.free(content);
    if (std.mem.indexOf(u8, content, "type = scripted") != null) return .oneshot;
    return .daemon;
}

/// The log file named in a service's definition, or null if its output does
/// not go to a file. Caller owns the result.
pub fn logFile(allocator: std.mem.Allocator, name: []const u8) !?[]const u8 {
    const source = try findSourcePath(allocator, name);
    defer if (source) |path| allocator.free(path);
    const content = try std.Io.Dir.cwd().readFileAlloc(io(), source orelse return error.FileNotFound, allocator, .limited(1024 * 1024));
    defer allocator.free(content);
    var file: ?[]const u8 = null;
    var to_file = true;
    var lines = std.mem.splitScalar(u8, content, '\n');
    while (lines.next()) |line| {
        const uncommented = line[0 .. std.mem.indexOfScalar(u8, line, '#') orelse line.len];
        const separator = std.mem.indexOfAny(u8, uncommented, "=:") orelse continue;
        const key = std.mem.trim(u8, uncommented[0..separator], " \t");
        const value = std.mem.trim(u8, uncommented[separator + 1 ..], " \t\r");
        if (std.mem.eql(u8, key, "logfile")) file = value;
        if (std.mem.eql(u8, key, "log-type")) to_file = std.mem.eql(u8, value, "file");
    }
    if (!to_file) return null;
    return try allocator.dupe(u8, file orelse return null);
}

/// Read persistent boot intent, independently of dinit's loaded/live graph.
pub fn isBootEnabled(allocator: std.mem.Allocator, name: []const u8) !bool {
    const source = try findSourcePath(allocator, paths.boot_bundle);
    defer if (source) |value| allocator.free(value);
    return bootFileEnables(allocator, source orelse return false, name);
}

fn bootFileEnables(allocator: std.mem.Allocator, source: []const u8, name: []const u8) !bool {
    const content = try std.Io.Dir.cwd().readFileAlloc(io(), source, allocator, .limited(1024 * 1024));
    defer allocator.free(content);
    var lines = std.mem.splitScalar(u8, content, '\n');
    while (lines.next()) |line| {
        const uncommented = line[0 .. std.mem.indexOfScalar(u8, line, '#') orelse line.len];
        const separator = std.mem.indexOfAny(u8, uncommented, "=:") orelse continue;
        const key = std.mem.trim(u8, uncommented[0..separator], " \t");
        const value = std.mem.trim(u8, uncommented[separator + 1 ..], " \t\r");
        if (std.mem.eql(u8, key, "depends-on") or std.mem.eql(u8, key, "waits-for") or
            std.mem.eql(u8, key, "depends-ms"))
        {
            if (std.mem.eql(u8, value, name)) return true;
        } else if (std.mem.eql(u8, key, "waits-for.d") or std.mem.eql(u8, key, "depends-on.d") or
            std.mem.eql(u8, key, "depends-ms.d"))
        {
            const directory = try std.fs.path.resolve(allocator, &.{ std.fs.path.dirname(source).?, value });
            defer allocator.free(directory);
            var dir = std.Io.Dir.openDirAbsolute(io(), directory, .{ .iterate = true }) catch |err| switch (err) {
                error.FileNotFound => continue,
                else => return err,
            };
            defer dir.close(io());
            var entries = dir.iterate();
            while (try entries.next(io())) |entry| {
                // Dinit uses the entry name, even when the symlink target is stale.
                if (std.mem.eql(u8, entry.name, name)) return true;
            }
        }
    }
    return false;
}

fn findSourcePath(allocator: std.mem.Allocator, name: []const u8) !?[]const u8 {
    for ([_][]const u8{ adminSources(), pkgSources() }) |base| {
        const candidate = try std.fs.path.join(allocator, &.{ base, name });
        errdefer allocator.free(candidate);
        std.Io.Dir.accessAbsolute(io(), candidate, .{}) catch |err| switch (err) {
            error.FileNotFound => {
                allocator.free(candidate);
                continue;
            },
            else => return err,
        };
        return candidate;
    }
    return null;
}

/// A template is a service named with a trailing '@' (for example "getty@").
/// dinit loads an instance such as "getty@tty1" from the template file
/// "getty@". A plain service name never owns instances.
pub fn isTemplateName(name: []const u8) bool {
    return name.len > 1 and name[name.len - 1] == '@';
}

/// The definition file that backs a loaded service name: the name itself, or
/// for an instance "base@arg" the template "base@".
pub fn definitionName(name: []const u8) []const u8 {
    const at = std.mem.indexOfScalar(u8, name, '@') orelse return name;
    if (at == 0 or at + 1 >= name.len) return name;
    return name[0 .. at + 1];
}

/// True when a loaded service belongs to a package-owned definition: an exact
/// match, or an instance of that definition when it is a template.
pub fn ownsLoadedService(definition: []const u8, loaded: []const u8) bool {
    if (std.mem.eql(u8, definition, loaded)) return true;
    if (!isTemplateName(definition)) return false;
    return loaded.len > definition.len and std.mem.startsWith(u8, loaded, definition);
}

/// Essential intent belongs to package metadata, even with an admin override.
pub fn isEssential(allocator: std.mem.Allocator, name: []const u8) !bool {
    return isEssentialIn(allocator, pkgSources(), name);
}

/// Look up the essential marker in `source_dir`. An instance such as "foo@x"
/// has no file of its own, so fall back to its template "foo@".
pub fn isEssentialIn(allocator: std.mem.Allocator, source_dir: []const u8, name: []const u8) !bool {
    if (try essentialMarker(allocator, source_dir, name)) return true;
    const definition = definitionName(name);
    if (std.mem.eql(u8, definition, name)) return false;
    return essentialMarker(allocator, source_dir, definition);
}

fn essentialMarker(allocator: std.mem.Allocator, source_dir: []const u8, name: []const u8) !bool {
    const source = try std.fs.path.join(allocator, &.{ source_dir, name });
    defer allocator.free(source);
    const content = std.Io.Dir.cwd().readFileAlloc(io(), source, allocator, .limited(1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    defer allocator.free(content);
    var lines = std.mem.splitScalar(u8, content, '\n');
    while (lines.next()) |line| {
        if (std.mem.eql(u8, std.mem.trim(u8, line, " \t\r"), "# mere: essential = true")) return true;
    }
    return false;
}

pub fn listServices(allocator: std.mem.Allocator) ![]const u8 {
    return checkedOutput(allocator, &.{ "dinitctl", "list" });
}

pub fn listedServiceName(line: []const u8) !?[]const u8 {
    if (std.mem.trim(u8, line, " \t\r").len == 0) return null;
    // Dinit 0.22.1 emits a ten-column status field, including nested brackets
    // for an explicitly started service: [[+]     ] name (pid: ...).
    if (line.len < 11 or line[0] != '[' or line[9] != ']' or line[10] != ' ')
        return error.ProcessFailed;
    var fields = std.mem.tokenizeAny(u8, line[11..], " \t\r");
    return fields.next() orelse error.ProcessFailed;
}

pub fn statusIsActive(content: []const u8) !bool {
    var lines = std.mem.splitScalar(u8, content, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (!std.mem.startsWith(u8, trimmed, "State:")) continue;
        var fields = std.mem.tokenizeAny(u8, trimmed[6..], " \t");
        const state = fields.next() orelse return error.ProcessFailed;
        if (std.ascii.eqlIgnoreCase(state, "stopped")) return false;
        if (std.ascii.eqlIgnoreCase(state, "started") or std.ascii.eqlIgnoreCase(state, "starting") or
            std.ascii.eqlIgnoreCase(state, "stopping")) return true;
        return error.ProcessFailed;
    }
    return error.ProcessFailed;
}

// ── Introspection ─────────────────────────────────────────────────

/// Return dinit's human-readable status output for a service.
pub fn status(allocator: std.mem.Allocator, name: []const u8) ![]const u8 {
    return checkedOutput(allocator, &.{ "dinitctl", "status", name });
}

/// Return true when dinit reports the service as started.
pub fn isStarted(allocator: std.mem.Allocator, name: []const u8) !bool {
    return succeeds(allocator, &.{ "dinitctl", "is-started", name });
}

/// Return true when dinit reports the service as failed.
pub fn isFailed(allocator: std.mem.Allocator, name: []const u8) !bool {
    return succeeds(allocator, &.{ "dinitctl", "is-failed", name });
}

/// Append the dinit settings that send a service's output to `target`.
/// Nothing is written for `none`, which is dinit's default.
pub fn appendLogSetting(
    allocator: std.mem.Allocator,
    content: *std.ArrayList(u8),
    name: []const u8,
    target: LogTarget,
) error{OutOfMemory}!void {
    switch (target) {
        .file => {
            try content.appendSlice(allocator, "logfile = " ++ paths.log_root ++ "/");
            try content.appendSlice(allocator, name);
            try content.appendSlice(allocator, ".log\n");
        },
        .buffer => try content.appendSlice(allocator, "log-type = buffer\n"),
        // Shared, so that it neither waits for nor blocks a service that needs
        // the console to itself, such as the recovery login.
        .console => try content.appendSlice(allocator, "options = shares-console\n"),
        .none => {},
    }
}

/// Append the dinit setting for how a daemon says that it is ready.
pub fn appendReadiness(
    allocator: std.mem.Allocator,
    content: *std.ArrayList(u8),
    readiness: Readiness,
) error{OutOfMemory}!void {
    const line = switch (readiness) {
        .fd => |fd| try allocator.print("ready-notification = pipefd:{d}\n", .{fd}),
        .variable => |name| try allocator.print("ready-notification = pipevar:{s}\n", .{name}),
    };
    defer allocator.free(line);
    try content.appendSlice(allocator, line);
}

test "appendReadiness names the descriptor or the variable" {
    const allocator = std.testing.allocator;
    var content: std.ArrayList(u8) = .empty;
    defer content.deinit(allocator);
    try appendReadiness(allocator, &content, .{ .fd = 3 });
    try appendReadiness(allocator, &content, .{ .variable = "READY_FD" });
    try std.testing.expectEqualStrings("ready-notification = pipefd:3\nready-notification = pipevar:READY_FD\n", content.items);
}

/// Return buffered dinit output. This is distinct from a configured logfile;
/// callers may fall back to the logfile when the service has no output buffer.
pub fn catlog(allocator: std.mem.Allocator, name: []const u8) ![]const u8 {
    return checkedOutput(allocator, &.{ "dinitctl", "catlog", name });
}

fn checkedOutput(allocator: std.mem.Allocator, argv: []const []const u8) ![]const u8 {
    const result = try run(allocator, argv);
    defer allocator.free(result.stderr);
    if (result.term != .exited or result.term.exited != 0) {
        allocator.free(result.stdout);
        return error.ProcessFailed;
    }
    return result.stdout;
}

fn succeeds(allocator: std.mem.Allocator, argv: []const []const u8) !bool {
    const result = try run(allocator, argv);
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    if (result.term != .exited) return error.ProcessFailed;
    return result.term.exited == 0;
}

// ── Helpers ───────────────────────────────────────────────────────

/// What `report` wrote in a test build. Tests never write these messages to
/// the process's stderr: when any test fails, the Zig build runner prints all
/// of the test binary's stderr beside the failure, and an expected
/// "dinitctl reload failed" there reads like the cause. A test that expects a
/// report checks it here with `expectReports`.
var test_reports: [4096]u8 = undefined;
var test_reports_len: usize = 0;

/// Tell the person running mere that a dinitctl step failed, on stderr.
fn report(ctx: *mere.Context, comptime fmt: []const u8, args: anytype) void {
    if (builtin.is_test) {
        var writer: std.Io.Writer = .fixed(test_reports[test_reports_len..]);
        ctx.ignore(writer.print(fmt, args), "recording a dinitctl report in a test");
        test_reports_len += writer.end;
        return;
    }
    var buf: [256]u8 = undefined;
    var writer = std.Io.File.stderr().writerStreaming(io(), &buf);
    ctx.ignore(writer.interface.print(fmt, args), "writing a dinitctl report to stderr");
    ctx.ignore(writer.interface.flush(), "writing a dinitctl report to stderr");
}

/// Like `exec`, but names the failing step so a refused reload is not
/// mistaken for a failed start.
fn execStep(ctx: *mere.Context, step: []const u8, argv: []const []const u8) !void {
    exec(ctx, argv) catch |err| {
        report(ctx, "dinitctl {s} failed for '{s}'\n", .{ step, argv[argv.len - 1] });
        return err;
    };
}

/// Run a dinitctl command. A failure is recorded against the command, and
/// dinitctl's own message, if it gave one, is passed on.
fn exec(ctx: *mere.Context, argv: []const []const u8) !void {
    const allocator = ctx.allocator;
    const result = run(allocator, argv) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return ctx.failFmt(error.ProcessFailed, argv[0], "could not run it ({s})", .{@errorName(err)});
    };
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    if (result.term != .exited or result.term.exited != 0) {
        if (result.stderr.len > 0) report(ctx, "{s}", .{result.stderr});
        return switch (result.term) {
            .exited => |code| ctx.failFmt(error.ProcessFailed, argv[0], "exited with status {d}", .{code}),
            else => ctx.fail(error.ProcessFailed, argv[0], "did not exit normally"),
        };
    }
}

/// Runs a command and returns its result. Replaced in tests so the exact
/// dinitctl calls can be recorded and canned answers returned.
pub const Runner = *const fn (std.mem.Allocator, []const []const u8) anyerror!std.process.RunResult;

var runner: Runner = defaultRunner;

fn defaultRunner(allocator: std.mem.Allocator, argv: []const []const u8) anyerror!std.process.RunResult {
    return std.process.run(allocator, io(), .{ .argv = argv });
}

/// Test hook: route every dinitctl call through `replacement`. Pass null to restore.
pub fn setRunnerForTest(replacement: ?Runner) void {
    runner = replacement orelse defaultRunner;
}

pub fn run(allocator: std.mem.Allocator, argv: []const []const u8) !std.process.RunResult {
    return runner(allocator, argv);
}

test "boot intent reads native dependencies and directory entries" {
    const th = @import("test_helpers.zig");
    var env = try th.createTestEnv();
    defer {
        env.cleanup();
        std.testing.allocator.destroy(env);
    }
    const allocator = env.ctx.allocator;
    const boot = try std.fs.path.join(allocator, &.{ env.path, "boot" });
    defer allocator.free(boot);
    const dependencies = try std.fs.path.join(allocator, &.{ env.path, "boot.d" });
    defer allocator.free(dependencies);
    try path_mod.ensureDirExists(dependencies);
    var file = try std.Io.Dir.createFileAbsolute(io(), boot, .{});
    try file.writeStreamingAll(io(), "type = internal\ndepends-on = core\nwaits-for: optional\nwaits-for.d = boot.d\n# depends-on = ignored\n");
    file.close(io());
    try std.testing.expect(try bootFileEnables(allocator, boot, "core"));
    try std.testing.expect(try bootFileEnables(allocator, boot, "optional"));
    try std.testing.expect(!try bootFileEnables(allocator, boot, "ignored"));
    try std.testing.expect(!try bootFileEnables(allocator, boot, "daemon"));
    const link = try std.fs.path.join(allocator, &.{ dependencies, "daemon" });
    defer allocator.free(link);
    try std.Io.Dir.symLinkAbsolute(io(), "/nonexistent-service-source", link, .{});
    try std.testing.expect(try bootFileEnables(allocator, boot, "daemon"));
    try std.Io.Dir.deleteFileAbsolute(io(), link);
    try std.testing.expect(!try bootFileEnables(allocator, boot, "daemon"));
}

test "boot intent live-state parsing fails closed and matches complete names" {
    try std.testing.expectEqualStrings("worker", (try listedServiceName("[[+]     ] worker (pid: 7)")).?);
    try std.testing.expectEqualStrings("worker-old", (try listedServiceName("[{+}     ] worker-old")).?);
    try std.testing.expectError(error.ProcessFailed, listedServiceName("unknown list format"));
    try std.testing.expect(try statusIsActive("    State: started\n"));
    try std.testing.expect(try statusIsActive("    State: stopping\n"));
    try std.testing.expect(!try statusIsActive("    State: STOPPED (dependency failed/terminated)\n"));
    try std.testing.expectError(error.ProcessFailed, statusIsActive("socket error\n"));
}

// ── Command sequencing and template handling ──────────────────────────────
// Test names contain "boot intent" so the existing build.zig filter runs them.

var recorded: std.ArrayList([]const u8) = .empty;
var canned_status: []const u8 = "";
var canned_failures: []const []const u8 = &.{};

fn recordingRunner(allocator: std.mem.Allocator, argv: []const []const u8) anyerror!std.process.RunResult {
    var joined: std.ArrayList(u8) = .empty;
    defer joined.deinit(std.testing.allocator);
    for (argv, 0..) |part, i| {
        if (i > 0) try joined.append(std.testing.allocator, ' ');
        try joined.appendSlice(std.testing.allocator, part);
    }
    try recorded.append(std.testing.allocator, try std.testing.allocator.dupe(u8, joined.items));
    var code: u8 = 0;
    for (canned_failures) |prefix| {
        if (std.mem.startsWith(u8, joined.items, prefix)) code = 1;
    }
    const is_status = argv.len > 1 and std.mem.eql(u8, argv[1], "status");
    const stdout = try allocator.dupe(u8, if (is_status) canned_status else "ok\n");
    errdefer allocator.free(stdout);
    const stderr = try allocator.dupe(u8, if (code != 0) "refused\n" else "note\n");
    return .{ .term = .{ .exited = code }, .stdout = stdout, .stderr = stderr };
}

fn resetRecording() void {
    for (recorded.items) |item| std.testing.allocator.free(item);
    recorded.clearAndFree(std.testing.allocator);
    canned_status = "";
    canned_failures = &.{};
    test_reports_len = 0;
}

fn testContext() mere.Context {
    return mere.Context.init(std.testing.allocator, "/");
}

fn expectReports(expected: []const u8) !void {
    try std.testing.expectEqualStrings(expected, test_reports[0..test_reports_len]);
}

fn expectCalls(expected: []const []const u8) !void {
    try std.testing.expectEqual(expected.len, recorded.items.len);
    for (expected, recorded.items) |want, got| try std.testing.expectEqualStrings(want, got);
}

test "boot intent start reloads a stopped service before starting it" {
    setRunnerForTest(recordingRunner);
    var ctx = testContext();
    defer ctx.deinit();
    defer setRunnerForTest(null);
    defer resetRecording();
    resetRecording();
    canned_status = "    State: stopped\n";
    try startService(&ctx, "worker");
    try expectCalls(&.{ "dinitctl status worker", "dinitctl reload worker", "dinitctl start worker" });
}

test "boot intent start does not reload a started service" {
    setRunnerForTest(recordingRunner);
    var ctx = testContext();
    defer ctx.deinit();
    defer setRunnerForTest(null);
    defer resetRecording();
    resetRecording();
    canned_status = "    State: started\n";
    try startService(&ctx, "worker");
    try expectCalls(&.{ "dinitctl status worker", "dinitctl start worker" });
}

test "boot intent start does not reload a service that is starting or stopping" {
    setRunnerForTest(recordingRunner);
    var ctx = testContext();
    defer ctx.deinit();
    defer setRunnerForTest(null);
    defer resetRecording();
    for ([_][]const u8{ "    State: starting\n", "    State: stopping\n" }) |state| {
        resetRecording();
        canned_status = state;
        try startService(&ctx, "worker");
        try expectCalls(&.{ "dinitctl status worker", "dinitctl start worker" });
    }
}

test "boot intent start proceeds without reload when the service is not loaded" {
    setRunnerForTest(recordingRunner);
    var ctx = testContext();
    defer ctx.deinit();
    defer setRunnerForTest(null);
    defer resetRecording();
    resetRecording();
    canned_failures = &.{"dinitctl status"};
    try startService(&ctx, "worker");
    try expectCalls(&.{ "dinitctl status worker", "dinitctl start worker" });
}

test "boot intent start stops before starting when the reload is refused" {
    setRunnerForTest(recordingRunner);
    var ctx = testContext();
    defer ctx.deinit();
    defer setRunnerForTest(null);
    defer resetRecording();
    resetRecording();
    canned_status = "    State: stopped\n";
    canned_failures = &.{"dinitctl reload"};
    try std.testing.expectError(error.ProcessFailed, startService(&ctx, "worker"));
    try expectCalls(&.{ "dinitctl status worker", "dinitctl reload worker" });
    // dinitctl's own message, then which step it came from.
    try expectReports("refused\ndinitctl reload failed for 'worker'\n");
}

test "boot intent restart reloads then restarts and stops if the reload fails" {
    setRunnerForTest(recordingRunner);
    var ctx = testContext();
    defer ctx.deinit();
    defer setRunnerForTest(null);
    defer resetRecording();
    resetRecording();
    try restartService(&ctx, "worker");
    try expectCalls(&.{ "dinitctl reload worker", "dinitctl restart worker" });
    try expectReports("");

    resetRecording();
    canned_failures = &.{"dinitctl reload"};
    try std.testing.expectError(error.ProcessFailed, restartService(&ctx, "worker"));
    try expectCalls(&.{"dinitctl reload worker"});
    try expectReports("refused\ndinitctl reload failed for 'worker'\n");
}

test "boot intent template ownership matches instances only of a template" {
    try std.testing.expect(ownsLoadedService("getty@", "getty@tty1"));
    try std.testing.expect(ownsLoadedService("worker", "worker"));
    try std.testing.expect(!ownsLoadedService("foo", "foo@x"));
    try std.testing.expect(!ownsLoadedService("getty@", "getty"));
    try std.testing.expect(ownsLoadedService("getty@", "getty@"));
}

test "boot intent essential lookup falls back from an instance to its template" {
    const th = @import("test_helpers.zig");
    var env = try th.createTestEnv();
    defer {
        env.cleanup();
        std.testing.allocator.destroy(env);
    }
    const allocator = env.ctx.allocator;
    const template = try std.fs.path.join(allocator, &.{ env.path, "getty@" });
    defer allocator.free(template);
    var file = try std.Io.Dir.createFileAbsolute(io(), template, .{});
    try file.writeStreamingAll(io(), "type = process\n# mere: essential = true\n");
    file.close(io());
    try std.testing.expect(try isEssentialIn(allocator, env.path, "getty@"));
    try std.testing.expect(try isEssentialIn(allocator, env.path, "getty@tty1"));
    try std.testing.expect(!try isEssentialIn(allocator, env.path, "other@tty1"));
    try std.testing.expect(!try isEssentialIn(allocator, env.path, "getty"));
}

// Inject an allocation failure at every allocation in turn. Each function must
// either succeed or return OutOfMemory, and must release everything either way.

fn sweepStart(allocator: std.mem.Allocator) error{OutOfMemory}!void {
    setRunnerForTest(recordingRunner);
    defer setRunnerForTest(null);
    canned_status = "    State: stopped\n";
    // Only the allocator the operation uses is made to fail.
    var base = testContext();
    defer base.deinit();
    var ctx = base;
    ctx.allocator = allocator;
    defer if (ctx.diag_arena) |*arena| arena.deinit();
    // The sweep only cares that nothing is left behind, so fold the outcome
    // into OutOfMemory/success.
    startService(&ctx, "worker") catch return error.OutOfMemory;
    restartService(&ctx, "worker") catch return error.OutOfMemory;
}

test "boot intent start and restart release their allocations on every failure point" {
    defer resetRecording();
    try std.testing.checkAllAllocationFailures(std.testing.allocator, sweepStart, .{});
}

fn sweepScan(allocator: std.mem.Allocator, pkg: []const u8, admin: []const u8) !void {
    setSourceDirsForTest(pkg, admin);
    defer setSourceDirsForTest(null, null);
    var base = testContext();
    defer base.deinit();
    var ctx = base;
    ctx.allocator = allocator;
    defer if (ctx.diag_arena) |*arena| arena.deinit();
    const names = try scanSourceNames(&ctx);
    for (names) |name| allocator.free(name);
    allocator.free(names);
}

test "boot intent scanning service names releases its allocations on every failure point" {
    const th = @import("test_helpers.zig");
    var env = try th.createTestEnv();
    defer {
        env.cleanup();
        std.testing.allocator.destroy(env);
    }
    const a = env.ctx.allocator;
    const pkg = try std.fs.path.join(a, &.{ env.path, "pkg.d" });
    defer a.free(pkg);
    const admin = try std.fs.path.join(a, &.{ env.path, "admin.d" });
    defer a.free(admin);
    try path_mod.ensureDirExists(pkg);
    try path_mod.ensureDirExists(admin);
    for ([_][]const u8{ "alpha", "beta", "gamma" }) |name| {
        const f = try std.fs.path.join(a, &.{ pkg, name });
        defer a.free(f);
        var file = try std.Io.Dir.createFileAbsolute(io(), f, .{});
        file.close(io());
    }
    // An override present in both directories exercises the duplicate path.
    const over = try std.fs.path.join(a, &.{ admin, "beta" });
    defer a.free(over);
    var file = try std.Io.Dir.createFileAbsolute(io(), over, .{});
    file.close(io());

    try std.testing.checkAllAllocationFailures(std.testing.allocator, sweepScan, .{ pkg, admin });
}

test "an administrator's service file that cannot be read does not give way to the package's" {
    const th = @import("test_helpers.zig");
    var env = try th.createTestEnv();
    defer {
        env.cleanup();
        std.testing.allocator.destroy(env);
    }
    const allocator = env.ctx.allocator;
    const pkg = try std.fs.path.join(allocator, &.{ env.path, "pkg" });
    defer allocator.free(pkg);
    const admin = try std.fs.path.join(allocator, &.{ env.path, "admin" });
    defer allocator.free(admin);
    try env.tmp.dir.createDirPath(io(), "admin");
    try env.tmp.dir.createDirPath(io(), "pkg");
    try env.tmp.dir.writeFile(io(), .{ .sub_path = "pkg/worker", .data = "" });
    source_dirs_override = .{ .pkg = pkg, .admin = admin };
    defer source_dirs_override = null;

    const found = (try findSourcePath(allocator, "worker")).?;
    defer allocator.free(found);
    try std.testing.expect(std.mem.endsWith(u8, found, "/pkg/worker"));
    try std.testing.expectEqual(null, try findSourcePath(allocator, "other"));

    try env.tmp.dir.symLink(io(), "worker", "admin/worker", .{});
    try std.testing.expectError(error.SymLinkLoop, findSourcePath(allocator, "worker"));
}
