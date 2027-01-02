/// Provider-neutral service management facade.
///
/// The public functions in this module are the interface used by `mere`
/// commands. The current provider is s6-rc; future providers should implement
/// this surface rather than leaking provider commands into the CLI.
const std = @import("std");
const mere = @import("mere.zig");
const errors = @import("errors.zig");
const path_mod = @import("path.zig");
const s6rc = @import("s6rc.zig");
const dinit = @import("dinit.zig");

const Std = errors.StandardErrors;
pub const ServiceError = Std.OutOfMemory || Std.FileSystem || Std.PermissionDenied || error{
    InvalidConfig,
    InvalidInput,
    ProcessFailed,
    NoLogDirectory,
    NoLogFile,
    UnsupportedProvider,
};

pub const ServiceKind = enum {
    daemon,
    oneshot,
    unknown,

    pub fn label(self: ServiceKind) []const u8 {
        return switch (self) {
            .daemon => "longrun",
            .oneshot => "oneshot",
            .unknown => "unknown",
        };
    }
};

pub const BootState = enum {
    enabled,
    disabled,
    essential,
    masked,
    available,
    unknown,

    pub fn label(self: BootState) []const u8 {
        return switch (self) {
            .enabled => "enabled",
            .disabled => "disabled",
            .essential => "essential",
            .masked => "masked",
            .available => "available",
            .unknown => "unknown",
        };
    }
};

pub const StatusDetail = struct {
    name: []const u8,
    kind: ServiceKind,
    boot_state: BootState,
    state: []const u8,
    dependencies: std.ArrayList([]const u8),
    pipeline: ?[]const u8 = null,
    log_dir: ?[]const u8 = null,

    /// Free what the detail owns, which is all of it but `name`.
    pub fn deinit(self: *StatusDetail, allocator: std.mem.Allocator) void {
        allocator.free(self.state);
        for (self.dependencies.items) |dep| allocator.free(dep);
        self.dependencies.deinit(allocator);
        if (self.pipeline) |pipeline| allocator.free(pipeline);
        if (self.log_dir) |log_dir| allocator.free(log_dir);
    }
};

pub const ListEntry = struct {
    /// Owned; free with `freeList`.
    name: []const u8,
    boot_state: BootState,
    /// A static string.
    state: []const u8,
};

pub fn freeList(ctx: *mere.Context, entries: []ListEntry) void {
    const allocator = ctx.allocator;
    for (entries) |entry| allocator.free(entry.name);
    allocator.free(entries);
}

pub fn start(ctx: *mere.Context, name: []const u8) ServiceError!void {
    switch (try activeProvider(ctx)) {
        .s6rc => {
            refreshS6Database(ctx, name);
            try s6rc.startService(ctx, name);
        },
        .dinit => try dinit.startService(ctx, name),
    }
}

pub fn stop(ctx: *mere.Context, name: []const u8) ServiceError!void {
    switch (try activeProvider(ctx)) {
        .s6rc => {
            refreshS6Database(ctx, name);
            try s6rc.stopService(ctx, name);
        },
        .dinit => try dinit.stopService(ctx, name),
    }
}

pub fn restart(ctx: *mere.Context, name: []const u8) ServiceError!void {
    switch (try activeProvider(ctx)) {
        .s6rc => {
            refreshS6Database(ctx, name);
            // Taking down a service that is already down succeeds, so a
            // failure here means it is still running: starting it would
            // change nothing and report a restart that did not happen.
            try s6rc.stopService(ctx, name);
            try s6rc.startService(ctx, name);
        },
        .dinit => try dinit.restartService(ctx, name),
    }
}

/// Bring s6-rc's live database up to date before a start or stop. A failure
/// does not stop the command: the database already installed still knows
/// the service, so it goes ahead with that one and says so, since a change
/// to the service's definition is then not in effect. s6's own message is
/// already on stderr.
fn refreshS6Database(ctx: *mere.Context, name: []const u8) void {
    s6rc.ensureInstalled(ctx) catch |err| {
        mere.ui.emit.logFmtSeverity(
            ctx,
            .service,
            .warn,
            "could not bring the s6-rc live database up to date ({s}); using the one already installed for {s}",
            .{ @errorName(err), name },
        );
        // The failure is handled; its record must not explain a later one.
        ctx.diagnostic_context = null;
    };
}

pub fn enable(ctx: *mere.Context, name: []const u8) ServiceError!void {
    switch (try activeProvider(ctx)) {
        .s6rc => {
            try s6rc.ensureRepo(ctx);
            try s6rc.repoSync(ctx);
            try s6rc.setChange(ctx, "active", name);
            try s6rc.setCommit(ctx);
            try s6rc.setInstall(ctx);
        },
        .dinit => try dinit.enableService(ctx, name),
    }
}

pub fn disable(ctx: *mere.Context, name: []const u8) ServiceError!void {
    switch (try activeProvider(ctx)) {
        .s6rc => {
            try s6rc.setChange(ctx, "latent", name);
            try s6rc.setCommit(ctx);
            try s6rc.setInstall(ctx);
        },
        .dinit => {
            if (dinit.isEssential(ctx.allocator, name) catch |err| return dinitQueryFailure(ctx, err, name, "whether it is essential"))
                return ctx.fail(error.InvalidInput, name, "essential boot services cannot be disabled");
            try dinit.disableService(ctx, name);
        },
    }
}

pub fn reload(ctx: *mere.Context, name: []const u8) ServiceError!void {
    switch (try activeProvider(ctx)) {
        .s6rc => try s6rc.reloadService(ctx, name),
        .dinit => try dinit.reloadService(ctx, name),
    }
}

pub fn status(ctx: *mere.Context, name: []const u8) ServiceError!StatusDetail {
    switch (try activeProvider(ctx)) {
        .s6rc => return statusS6Rc(ctx, name),
        .dinit => return statusDinit(ctx, name),
    }
}

fn statusS6Rc(ctx: *mere.Context, name: []const u8) ServiceError!StatusDetail {
    const kind = queryKind(ctx, name);
    const is_up = isUp(ctx, name);

    var detail = StatusDetail{
        .name = name,
        .kind = kind,
        .boot_state = queryBootState(ctx, name),
        .state = try queryState(ctx, name, kind, is_up),
        .dependencies = .empty,
    };
    errdefer detail.deinit(ctx.allocator);

    try queryDependencies(ctx, name, &detail.dependencies);

    if (kind == .daemon) {
        detail.pipeline = try queryPipeline(ctx, name);
        detail.log_dir = try queryLogDir(ctx, name);
    }

    return detail;
}

fn statusDinit(ctx: *mere.Context, name: []const u8) ServiceError!StatusDetail {
    const allocator = ctx.allocator;
    const raw = dinit.status(allocator, name) catch |err| return dinitQueryFailure(ctx, err, name, "its state from dinitctl status");
    defer allocator.free(raw);

    const kind = dinit.serviceKind(allocator, name) catch |err| return dinitQueryFailure(ctx, err, name, "its definition");
    const state = try dinitState(allocator, raw);
    errdefer allocator.free(state);
    const essential = dinit.isEssential(allocator, name) catch |err| return dinitQueryFailure(ctx, err, name, "whether it is essential");
    const boot_state: BootState = if (essential) .essential else if (dinit.isBootEnabled(allocator, name) catch |err| return dinitQueryFailure(ctx, err, name, "whether it is enabled at boot")) .enabled else .disabled;
    const log_file = try dinitLogPath(ctx, name);

    return .{
        .name = name,
        .kind = if (kind == .daemon) .daemon else .oneshot,
        .boot_state = boot_state,
        .state = state,
        .dependencies = .empty,
        .log_dir = log_file,
    };
}

/// A failed dinit query is a process failure, recorded against the service
/// with what was being read. Running out of memory stays out-of-memory so
/// callers can tell the two apart.
fn dinitQueryFailure(ctx: *mere.Context, err: anyerror, name: []const u8, comptime what: []const u8) ServiceError {
    if (err == error.OutOfMemory) return error.OutOfMemory;
    return ctx.failFmt(error.ProcessFailed, name, "could not read " ++ what ++ " ({s})", .{@errorName(err)});
}

fn dinitState(allocator: std.mem.Allocator, raw: []const u8) ServiceError![]const u8 {
    var lines = std.mem.splitScalar(u8, raw, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t");
        if (std.mem.startsWith(u8, trimmed, "State:")) {
            return allocator.dupe(u8, std.mem.trim(u8, trimmed["State:".len..], " \t")) catch error.OutOfMemory;
        }
    }
    return allocator.dupe(u8, "unknown") catch error.OutOfMemory;
}

/// The log file of a service that has one. A service without a definition has
/// none.
fn dinitLogPath(ctx: *mere.Context, name: []const u8) ServiceError!?[]const u8 {
    if (name.len == 0 or std.mem.indexOfAny(u8, name, "/\\") != null) return null;
    return dinit.logFile(ctx.allocator, name) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return dinitQueryFailure(ctx, err, name, "its log setting"),
    };
}

/// Caller owns the returned slice and each entry name; free with `freeList`.
pub fn list(ctx: *mere.Context) ServiceError![]ListEntry {
    switch (try activeProvider(ctx)) {
        .s6rc => return listS6Rc(ctx),
        .dinit => return listDinit(ctx),
    }
}

fn listS6Rc(ctx: *mere.Context) ServiceError![]ListEntry {
    const allocator = ctx.allocator;
    const all_names = try s6rc.scanSourceNames(ctx);
    defer allocator.free(all_names);

    var entries: std.ArrayList(ListEntry) = .empty;
    errdefer {
        for (entries.items) |entry| allocator.free(entry.name);
        entries.deinit(allocator);
    }

    // Every scanned name is owned here and freed exactly once: either it moves
    // into an entry, or it is released when skipped or when a failure stops the
    // loop. `visited` is the number of names already settled.
    var visited: usize = 0;
    errdefer for (all_names[visited..]) |name| allocator.free(name);

    for (all_names) |name| {
        const boot_state = queryBootState(ctx, name);
        if (boot_state == .essential and queryKind(ctx, name) == .oneshot) {
            allocator.free(name);
            visited += 1;
            continue;
        }

        try entries.append(allocator, .{
            .name = name,
            .boot_state = boot_state,
            .state = if (isFailingLongrun(ctx, name)) "failing" else if (isUp(ctx, name)) "up" else "-",
        });
        visited += 1;
    }

    std.mem.sort(ListEntry, entries.items, {}, struct {
        fn lessThan(_: void, a: ListEntry, b: ListEntry) bool {
            return std.mem.order(u8, a.name, b.name) == .lt;
        }
    }.lessThan);

    return try entries.toOwnedSlice(allocator);
}

fn listDinit(ctx: *mere.Context) ServiceError![]ListEntry {
    const allocator = ctx.allocator;
    const all_names = try dinit.scanSourceNames(ctx);
    defer allocator.free(all_names);

    var entries: std.ArrayList(ListEntry) = .empty;
    errdefer {
        for (entries.items) |entry| allocator.free(entry.name);
        entries.deinit(allocator);
    }

    // Every scanned name is owned here. `moved` counts those already handed to
    // an entry, so a failure part way releases exactly the rest.
    var moved: usize = 0;
    errdefer for (all_names[moved..]) |name| allocator.free(name);

    for (all_names) |name| {
        const failed = dinit.isFailed(allocator, name) catch |err| return dinitQueryFailure(ctx, err, name, "whether it failed");
        const started = dinit.isStarted(allocator, name) catch |err| return dinitQueryFailure(ctx, err, name, "whether it is started");
        const boot_enabled = dinit.isBootEnabled(allocator, name) catch |err| return dinitQueryFailure(ctx, err, name, "whether it is enabled at boot");
        const essential = dinit.isEssential(allocator, name) catch |err| return dinitQueryFailure(ctx, err, name, "whether it is essential");
        try entries.append(allocator, .{
            .name = name,
            .boot_state = if (essential) .essential else if (boot_enabled) .enabled else .disabled,
            .state = if (failed) "failed" else if (started) "started" else "stopped",
        });
        moved += 1;
    }

    std.mem.sort(ListEntry, entries.items, {}, struct {
        fn lessThan(_: void, a: ListEntry, b: ListEntry) bool {
            return std.mem.order(u8, a.name, b.name) == .lt;
        }
    }.lessThan);
    return try entries.toOwnedSlice(allocator);
}

/// Caller owns returned log output and must free it with `ctx.allocator`.
pub fn readLogs(ctx: *mere.Context, name: []const u8) ServiceError![]const u8 {
    switch (try activeProvider(ctx)) {
        .s6rc => return readLogsS6Rc(ctx, name),
        .dinit => return dinit.catlog(ctx.allocator, name) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            // A service with no output buffer may still have a log file.
            ctx.debug("dinitctl catlog {s} failed ({s}); reading its log file", .{ name, @errorName(err) });
            return readDinitLogFile(ctx, name);
        },
    }
}

fn readDinitLogFile(ctx: *mere.Context, name: []const u8) ServiceError![]const u8 {
    const allocator = ctx.allocator;
    const log_path = try dinitLogPath(ctx, name) orelse return error.NoLogFile;
    defer allocator.free(log_path);
    const file = path_mod.openExistingFile(log_path) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return error.NoLogFile,
        else => return logFailure(ctx, err, log_path, "could not open it"),
    };
    defer file.close(path_mod.currentIo());
    const stat = file.stat(path_mod.currentIo()) catch |err| return logFailure(ctx, err, log_path, "could not read its size");
    if (stat.kind != .file) return ctx.fail(error.FileSystem, log_path, "it is not a regular file");
    if (stat.size > 16 * 1024 * 1024) return ctx.fail(error.FileSystem, log_path, "the log is larger than 16 MiB");
    const content = try allocator.alloc(u8, @intCast(stat.size));
    errdefer allocator.free(content);
    const read = file.readPositionalAll(path_mod.currentIo(), content, 0) catch |err| return logFailure(ctx, err, log_path, "could not read it");
    if (read != stat.size) return ctx.fail(error.FileSystem, log_path, "the log changed size while it was read");
    return content;
}

/// A log that exists but cannot be read, recorded against its path.
fn logFailure(ctx: *mere.Context, err: anyerror, path: []const u8, comptime what: []const u8) ServiceError {
    const mapped: ServiceError = switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.AccessDenied, error.PermissionDenied => error.PermissionDenied,
        else => error.FileSystem,
    };
    return ctx.failFmt(mapped, path, what ++ " ({s})", .{@errorName(err)});
}

fn readLogsS6Rc(ctx: *mere.Context, name: []const u8) ServiceError![]const u8 {
    const allocator = ctx.allocator;
    const log_dir = try logDirPath(allocator, name);
    defer allocator.free(log_dir);

    var dir = std.Io.Dir.cwd().openDir(path_mod.currentIo(), log_dir, .{}) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return error.NoLogDirectory,
        else => return logFailure(ctx, err, log_dir, "could not open the log directory"),
    };
    dir.close(path_mod.currentIo());

    const current = try allocator.print("{s}/current", .{log_dir});
    defer allocator.free(current);

    // The pipeline below exits with s6-tai64nlocal's status, not cat's, so a
    // log cat cannot read would come back empty. Open it here first, so that
    // failure is reported against the file.
    const file = path_mod.openExistingFile(current) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return error.NoLogFile,
        else => return logFailure(ctx, err, current, "could not open it"),
    };
    defer file.close(path_mod.currentIo());
    const stat = file.stat(path_mod.currentIo()) catch |err| return logFailure(ctx, err, current, "could not read its size");
    if (stat.kind != .file) return ctx.fail(error.FileSystem, current, "it is not a regular file");
    if (stat.size == 0) return try allocator.dupe(u8, "");

    const cat_cmd = try allocator.print("cat {s} | s6-tai64nlocal", .{current});
    defer allocator.free(cat_cmd);

    const result = s6rc.run(allocator, &.{ "sh", "-c", cat_cmd }) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        const mapped: ServiceError = if (err == error.AccessDenied) error.PermissionDenied else error.FileSystem;
        return ctx.failFmt(mapped, name, "failed to run log command ({s}): {s}", .{ cat_cmd, @errorName(err) });
    };
    defer allocator.free(result.stderr);
    if (result.term != .exited or result.term.exited != 0) {
        allocator.free(result.stdout);
        // cat says why it could not read the log, such as permission denied.
        const reason = std.mem.trim(u8, result.stderr, " \t\r\n");
        if (reason.len > 0) return ctx.failFmt(error.ProcessFailed, current, "could not read it: {s}", .{reason});
        return ctx.fail(error.ProcessFailed, current, "could not read it");
    }
    return result.stdout;
}

fn requireS6RcProvider(ctx: *mere.Context) ServiceError!void {
    const cfg = ctx.getConfig() catch |err| switch (err) {
        error.InvalidConfig => return error.InvalidConfig,
        error.ResourceLimitReached => return error.OutOfMemory,
    };
    switch (cfg.effectiveInitProvider()) {
        .s6rc => {},
        .dinit => return error.UnsupportedProvider,
    }
}

/// Resolve the active init provider, surfacing config-load errors in
/// the ServiceError vocabulary.
fn activeProvider(ctx: *mere.Context) ServiceError!mere.config.InitProvider {
    const cfg = ctx.getConfig() catch |err| switch (err) {
        error.InvalidConfig => return error.InvalidConfig,
        error.ResourceLimitReached => return error.OutOfMemory,
    };
    return cfg.effectiveInitProvider();
}

fn queryBootState(ctx: *mere.Context, name: []const u8) BootState {
    const allocator = ctx.allocator;
    const result = s6rc.run(allocator, &.{ "s6-rc-set-status", "-r", s6rc.paths.repository, "current", name }) catch
        return .unknown;
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);

    if (result.stdout.len == 0) return .unknown;
    const line = std.mem.trimEnd(u8, result.stdout, "\n");
    const sep = std.mem.indexOfScalar(u8, line, '/') orelse return .unknown;
    return parseBootState(line[sep + 1 ..]);
}

fn parseBootState(rx: []const u8) BootState {
    if (std.mem.eql(u8, rx, "active")) return .enabled;
    if (std.mem.eql(u8, rx, "usable")) return .disabled;
    if (std.mem.eql(u8, rx, "latent")) return .disabled;
    if (std.mem.eql(u8, rx, "always")) return .essential;
    if (std.mem.eql(u8, rx, "masked")) return .masked;
    if (std.mem.eql(u8, rx, "available")) return .available;
    return .unknown;
}

fn queryKind(ctx: *mere.Context, name: []const u8) ServiceKind {
    const allocator = ctx.allocator;
    const result = s6rc.run(allocator, &.{ "s6-rc-db", "-l", s6rc.paths.live_dir, "type", name }) catch
        return .unknown;
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);

    if (std.mem.startsWith(u8, result.stdout, "longrun")) return .daemon;
    if (std.mem.startsWith(u8, result.stdout, "oneshot")) return .oneshot;
    return .unknown;
}

fn isUp(ctx: *mere.Context, name: []const u8) bool {
    const allocator = ctx.allocator;
    const result = s6rc.run(allocator, &.{ "s6-rc", "-l", s6rc.paths.live_dir, "-a", "list" }) catch
        return false;
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);

    var iter = std.mem.splitScalar(u8, result.stdout, '\n');
    while (iter.next()) |line| {
        if (std.mem.eql(u8, line, name)) return true;
    }
    return false;
}

fn queryState(ctx: *mere.Context, name: []const u8, kind: ServiceKind, service_is_up: bool) ServiceError![]const u8 {
    const allocator = ctx.allocator;
    if (kind != .daemon) return try allocator.dupe(u8, if (service_is_up) "done" else "not run");

    const svc_path = try allocator.print("/run/service/{s}", .{name});
    defer allocator.free(svc_path);

    const result = s6rc.run(allocator, &.{ "s6-svstat", svc_path }) catch
        return try allocator.dupe(u8, if (service_is_up) "up" else "down");
    defer allocator.free(result.stderr);

    if (result.term == .exited and result.term.exited == 0 and result.stdout.len > 0) {
        defer allocator.free(result.stdout);
        return try allocator.dupe(u8, std.mem.trimEnd(u8, result.stdout, "\n"));
    }

    allocator.free(result.stdout);
    return try allocator.dupe(u8, if (service_is_up) "up" else "down");
}

fn isFailingLongrun(ctx: *mere.Context, name: []const u8) bool {
    const allocator = ctx.allocator;
    if (queryKind(ctx, name) != .daemon) return false;

    const svc_path = allocator.print("/run/service/{s}", .{name}) catch return false;
    defer allocator.free(svc_path);

    const result = s6rc.run(allocator, &.{ "s6-svstat", "-o", "up", svc_path }) catch return false;
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);

    return std.mem.startsWith(u8, result.stdout, "false");
}

fn queryDependencies(ctx: *mere.Context, name: []const u8, dependencies: *std.ArrayList([]const u8)) ServiceError!void {
    const allocator = ctx.allocator;
    const result = s6rc.run(allocator, &.{ "s6-rc-db", "-l", s6rc.paths.live_dir, "dependencies", name }) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        // Like the other s6 queries here, a dependency list s6 cannot give
        // leaves the status without it rather than failing it.
        ctx.debug("could not list the dependencies of {s} ({s})", .{ name, @errorName(err) });
        return;
    };
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);

    var iter = std.mem.splitScalar(u8, std.mem.trimEnd(u8, result.stdout, "\n"), '\n');
    while (iter.next()) |dep| {
        if (dep.len == 0 or std.mem.startsWith(u8, dep, "s6rc-") or std.mem.endsWith(u8, dep, "-log")) continue;
        const owned = try allocator.dupe(u8, dep);
        errdefer allocator.free(owned);
        try dependencies.append(allocator, owned);
    }
}

fn queryPipeline(ctx: *mere.Context, name: []const u8) ServiceError!?[]const u8 {
    const allocator = ctx.allocator;
    const result = s6rc.run(allocator, &.{ "s6-rc-db", "-l", s6rc.paths.live_dir, "pipeline", name }) catch return null;
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);

    if (result.stdout.len == 0) return null;
    return try allocator.dupe(u8, std.mem.trimEnd(u8, result.stdout, "\n"));
}

fn queryLogDir(ctx: *mere.Context, name: []const u8) ServiceError!?[]const u8 {
    const allocator = ctx.allocator;
    const log_dir = try logDirPath(allocator, name);
    errdefer allocator.free(log_dir);

    var dir = std.Io.Dir.cwd().openDir(path_mod.currentIo(), log_dir, .{}) catch |err| switch (err) {
        error.FileNotFound => {
            allocator.free(log_dir);
            return null;
        },
        else => {
            allocator.free(log_dir);
            return null;
        },
    };
    dir.close(path_mod.currentIo());
    return log_dir;
}

fn logDirPath(allocator: std.mem.Allocator, name: []const u8) ![]const u8 {
    return allocator.print("{s}/{s}", .{ logRoot(s6rc.paths.log_root), name });
}

/// Where service logs are kept: the provider's own place, or in tests a
/// temporary tree.
var log_root_override: ?[]const u8 = null;

fn logRoot(provider_root: []const u8) []const u8 {
    return log_root_override orelse provider_root;
}

test "dinit service operations use the provider adapter" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    var cfg = mere.config.Config.init(&test_env.ctx, test_env.ctx.allocator);
    cfg.init_provider = .dinit;
    test_env.ctx.configuration = cfg;

    // A nonexistent service reaches dinit rather than the old s6-rc-only
    // guard. The adapter reports the daemon's failure through ServiceError.
    try std.testing.expectError(error.ProcessFailed, status(&test_env.ctx, "definitely-not-loaded"));
}

test "service operations preserve config load diagnostics" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const config_path = try mere.config.getSystemConfigPath(&test_env.ctx);
    defer test_env.ctx.allocator.free(config_path);

    var file = try mere.path.makePathAndOpenFile(config_path);
    defer file.close(mere.path.currentIo());
    try file.writeStreamingAll(mere.path.currentIo(),
        \\settings {
        \\    init-provider "systemd"
        \\}
    );

    try std.testing.expectError(error.InvalidConfig, start(&test_env.ctx, "ntpd"));
    const diag = test_env.ctx.getDiagnosticContext();
    try std.testing.expectEqualStrings("settings.init-provider", diag.subject.?);
    try std.testing.expect(std.mem.indexOf(u8, diag.details.?, "systemd") != null);
}

// ── Essential services through the dinit facade ───────────────────────────

var test_status_text: []const u8 = "    State: started\n";
var test_failing_prefix: ?[]const u8 = null;
var test_commands_run: usize = 0;
var test_error_verb: ?[]const u8 = null;
var test_error_after: usize = 0;

fn essentialFacadeRunner(allocator: std.mem.Allocator, argv: []const []const u8) anyerror!std.process.RunResult {
    test_commands_run += 1;
    const verb = if (argv.len > 1) argv[1] else "";
    // Model dinitctl being unreachable for one query, as opposed to answering "no".
    if (test_error_verb) |failing| {
        if (std.mem.eql(u8, verb, failing)) {
            if (test_error_after == 0) return error.ProcessFailed;
            test_error_after -= 1;
        }
    }
    var code: u8 = 0;
    // is-started / is-failed answer through the exit code; status through stdout.
    if (std.mem.eql(u8, verb, "is-failed")) code = 1;
    if (std.mem.eql(u8, verb, "is-started")) code = 0;
    if (test_failing_prefix) |prefix| {
        if (std.mem.eql(u8, verb, prefix)) code = 1;
    }
    const stdout = try allocator.dupe(u8, if (std.mem.eql(u8, verb, "status")) test_status_text else "ok\n");
    errdefer allocator.free(stdout);
    const stderr = try allocator.dupe(u8, if (code != 0) "refused\n" else "note\n");
    return .{ .term = .{ .exited = code }, .stdout = stdout, .stderr = stderr };
}

const DinitFixture = struct {
    env: *@import("test_helpers.zig").TestEnv,
    pkg_dir: []const u8,
    admin_dir: []const u8,

    fn init() !DinitFixture {
        const th = @import("test_helpers.zig");
        const env = try th.createTestEnv();
        const a = env.ctx.allocator;
        var cfg = mere.config.Config.init(&env.ctx, a);
        cfg.init_provider = .dinit;
        env.ctx.configuration = cfg;
        const pkg_dir = try std.fs.path.join(a, &.{ env.path, "pkg.d" });
        const admin_dir = try std.fs.path.join(a, &.{ env.path, "admin.d" });
        try path_mod.ensureDirExists(pkg_dir);
        try path_mod.ensureDirExists(admin_dir);
        dinit.setSourceDirsForTest(pkg_dir, admin_dir);
        dinit.setRunnerForTest(essentialFacadeRunner);
        test_status_text = "    State: started\n";
        test_failing_prefix = null;
        test_commands_run = 0;
        test_error_verb = null;
        test_error_after = 0;
        return .{ .env = env, .pkg_dir = pkg_dir, .admin_dir = admin_dir };
    }

    fn deinit(self: *DinitFixture) void {
        dinit.setRunnerForTest(null);
        dinit.setSourceDirsForTest(null, null);
        const a = self.env.ctx.allocator;
        a.free(self.pkg_dir);
        a.free(self.admin_dir);
        self.env.cleanup();
        std.testing.allocator.destroy(self.env);
    }

    fn write(self: *DinitFixture, dir: []const u8, name: []const u8, content: []const u8) !void {
        const full = try std.fs.path.join(self.env.ctx.allocator, &.{ dir, name });
        defer self.env.ctx.allocator.free(full);
        var file = try std.Io.Dir.createFileAbsolute(path_mod.currentIo(), full, .{});
        defer file.close(path_mod.currentIo());
        try file.writeStreamingAll(path_mod.currentIo(), content);
    }
};

test "dinit disable refuses an essential service and runs no command" {
    var fx = try DinitFixture.init();
    defer fx.deinit();
    try fx.write(fx.pkg_dir, "must-run", "type = process\ncommand = /bin/true\n# mere: essential = true\n");
    try std.testing.expectError(error.InvalidInput, disable(&fx.env.ctx, "must-run"));
    try std.testing.expectEqual(@as(usize, 0), test_commands_run);
}

test "dinit disable refuses an essential service even when an administrator overrides its definition" {
    var fx = try DinitFixture.init();
    defer fx.deinit();
    try fx.write(fx.pkg_dir, "must-run", "type = process\ncommand = /bin/true\n# mere: essential = true\n");
    // The override replaces the command but carries no marker; the package
    // definition still decides whether the service is essential.
    try fx.write(fx.admin_dir, "must-run", "type = process\ncommand = /bin/other\n");
    try std.testing.expectError(error.InvalidInput, disable(&fx.env.ctx, "must-run"));
    try std.testing.expectEqual(@as(usize, 0), test_commands_run);
}

test "dinit disable of an ordinary service reaches dinitctl" {
    var fx = try DinitFixture.init();
    defer fx.deinit();
    try fx.write(fx.pkg_dir, "ordinary", "type = process\ncommand = /bin/true\n");
    try disable(&fx.env.ctx, "ordinary");
    try std.testing.expectEqual(@as(usize, 1), test_commands_run);
}

test "dinit disable refuses an instance of an essential template" {
    var fx = try DinitFixture.init();
    defer fx.deinit();
    try fx.write(fx.pkg_dir, "getty@", "type = process\ncommand = /bin/true\n# mere: essential = true\n");
    try std.testing.expectError(error.InvalidInput, disable(&fx.env.ctx, "getty@tty1"));
    try std.testing.expectEqual(@as(usize, 0), test_commands_run);
}

test "dinit status and list report an essential service as essential" {
    var fx = try DinitFixture.init();
    defer fx.deinit();
    try fx.write(fx.pkg_dir, "must-run", "type = process\ncommand = /bin/true\n# mere: essential = true\n");
    try fx.write(fx.pkg_dir, "ordinary", "type = process\ncommand = /bin/true\n");

    var detail = try status(&fx.env.ctx, "must-run");
    defer detail.deinit(fx.env.ctx.allocator);
    try std.testing.expectEqual(BootState.essential, detail.boot_state);
    try std.testing.expectEqualStrings("essential", detail.boot_state.label());

    var plain = try status(&fx.env.ctx, "ordinary");
    defer plain.deinit(fx.env.ctx.allocator);
    try std.testing.expect(plain.boot_state != BootState.essential);

    const entries = try list(&fx.env.ctx);
    defer freeList(&fx.env.ctx, entries);
    var seen_essential = false;
    var seen_other = false;
    for (entries) |entry| {
        if (std.mem.eql(u8, entry.name, "must-run")) {
            try std.testing.expectEqual(BootState.essential, entry.boot_state);
            seen_essential = true;
        }
        if (std.mem.eql(u8, entry.name, "ordinary")) {
            try std.testing.expect(entry.boot_state != BootState.essential);
            seen_other = true;
        }
    }
    try std.testing.expect(seen_essential and seen_other);
}

test "dinit status shows a log file only for a service that writes one" {
    var fx = try DinitFixture.init();
    defer fx.deinit();
    for ([_]struct { definition: []const u8, logs: ?[]const u8 }{
        .{ .definition = "type = process\nlogfile = /var/log/worker.log\n", .logs = "/var/log/worker.log" },
        .{ .definition = "type = scripted\nlogfile = /var/log/worker.log\n", .logs = "/var/log/worker.log" },
        .{ .definition = "type = process\nlogfile = /srv/own.log # moved\nlog-type = file\n", .logs = "/srv/own.log" },
        .{ .definition = "type = process\nlog-type = buffer\n", .logs = null },
        .{ .definition = "type = process\noptions = shares-console\n", .logs = null },
        .{ .definition = "type = process\n", .logs = null },
    }) |case| {
        try fx.write(fx.pkg_dir, "worker", case.definition);
        var detail = try status(&fx.env.ctx, "worker");
        defer detail.deinit(fx.env.ctx.allocator);
        if (case.logs) |logs| {
            try std.testing.expectEqualStrings(logs, detail.log_dir orelse return error.TestUnexpectedResult);
        } else {
            try std.testing.expect(detail.log_dir == null);
        }
    }
}

test "dinit status names the service when dinitctl status fails" {
    var fx = try DinitFixture.init();
    defer fx.deinit();
    try fx.write(fx.pkg_dir, "worker", "type = process\ncommand = /bin/true\n");
    test_failing_prefix = "status";
    try std.testing.expectError(error.ProcessFailed, status(&fx.env.ctx, "worker"));
    try errors.expectExplained(&fx.env.ctx, error.ProcessFailed, .{ .subject = "worker", .details = "dinitctl status" });
}

test "dinit status names the service when its definition cannot be read" {
    var fx = try DinitFixture.init();
    defer fx.deinit();
    // dinit knows the service, but no definition file exists for it.
    try std.testing.expectError(error.ProcessFailed, status(&fx.env.ctx, "worker"));
    try errors.expectExplained(&fx.env.ctx, error.ProcessFailed, .{ .subject = "worker", .details = "its definition (FileNotFound)" });
}

test "dinit commands record a dinitctl that fails or cannot be run" {
    var fx = try DinitFixture.init();
    defer fx.deinit();
    test_failing_prefix = "stop";
    try std.testing.expectError(error.ProcessFailed, stop(&fx.env.ctx, "worker"));
    try errors.expectExplained(&fx.env.ctx, error.ProcessFailed, .{ .subject = "dinitctl", .details = "exited with status 1" });

    test_error_verb = "signal";
    try std.testing.expectError(error.ProcessFailed, reload(&fx.env.ctx, "worker"));
    try errors.expectExplained(&fx.env.ctx, error.ProcessFailed, .{ .subject = "dinitctl", .details = "could not run it" });
}

test "dinit list fails naming a source directory it cannot read" {
    var fx = try DinitFixture.init();
    defer fx.deinit();
    try fx.write(fx.pkg_dir, "worker", "type = process\ncommand = /bin/true\n");
    // A regular file where a directory belongs cannot be opened as one,
    // whoever runs the test.
    const not_dir = try std.fs.path.join(fx.env.ctx.allocator, &.{ fx.env.path, "not-a-dir" });
    defer fx.env.ctx.allocator.free(not_dir);
    try fx.write(fx.env.path, "not-a-dir", "");
    dinit.setSourceDirsForTest(fx.pkg_dir, not_dir);
    try std.testing.expectError(error.FileSystem, list(&fx.env.ctx));
    try errors.expectExplained(&fx.env.ctx, error.FileSystem, .{ .subject = not_dir, .details = "NotDir" });

    // A source directory that does not exist holds no services.
    try std.Io.Dir.deleteFileAbsolute(path_mod.currentIo(), not_dir);
    const entries = try list(&fx.env.ctx);
    defer freeList(&fx.env.ctx, entries);
    try std.testing.expectEqual(@as(usize, 1), entries.len);
}

test "dinit logs tell an absent log file from one that cannot be read" {
    var fx = try DinitFixture.init();
    defer fx.deinit();
    // dinit holds no output buffer for the service, so its log file is read.
    test_failing_prefix = "catlog";
    const a = fx.env.ctx.allocator;

    // The service has no definition, and then one whose log file is missing.
    try std.testing.expectError(error.NoLogFile, readLogs(&fx.env.ctx, "worker"));
    const log_path = try std.fs.path.join(a, &.{ fx.env.path, "worker.log" });
    defer a.free(log_path);
    const definition = try a.print("type = process\nlogfile = {s}\n", .{log_path});
    defer a.free(definition);
    try fx.write(fx.pkg_dir, "worker", definition);
    try std.testing.expectError(error.NoLogFile, readLogs(&fx.env.ctx, "worker"));

    try path_mod.ensureDirExists(log_path);
    try std.testing.expectError(error.FileSystem, readLogs(&fx.env.ctx, "worker"));
    try errors.expectExplained(&fx.env.ctx, error.FileSystem, .{ .subject = log_path });

    try std.Io.Dir.deleteDirAbsolute(path_mod.currentIo(), log_path);
    try fx.write(fx.env.path, "worker.log", "started\n");
    const content = try readLogs(&fx.env.ctx, "worker");
    defer a.free(content);
    try std.testing.expectEqualStrings("started\n", content);

    // A file left from before the service logged elsewhere is not its log.
    try fx.write(fx.pkg_dir, "worker", "type = process\noptions = shares-console\n");
    try std.testing.expectError(error.NoLogFile, readLogs(&fx.env.ctx, "worker"));
}

test "dinit list releases every name when a query fails part way" {
    var fx = try DinitFixture.init();
    defer fx.deinit();
    try fx.write(fx.pkg_dir, "alpha", "type = process\ncommand = /bin/true\n");
    try fx.write(fx.pkg_dir, "beta", "type = process\ncommand = /bin/true\n");
    // An administrator override of beta must not produce a second copy of its name.
    try fx.write(fx.admin_dir, "beta", "type = process\ncommand = /bin/other\n");
    // Let the first name succeed so it has already moved into an entry, then
    // fail the second query. Both the moved entry and the unvisited name must
    // be released regardless of the order the directory scan returns them in.
    test_error_verb = "is-started";
    test_error_after = 1;
    try std.testing.expectError(error.ProcessFailed, list(&fx.env.ctx));
}

// ── s6rc facade: nothing may leak, with realistic command output ──────────
// Empty output cannot leak, so the fake answers every command with text, the
// way the real s6 tools do.

var s6_fail_verb: ?[]const u8 = null;
/// With `s6_fail_verb`, fail only the calls that also pass this argument.
var s6_fail_arg: ?[]const u8 = null;
/// A command that cannot be started at all, as when it is not installed.
var s6_spawn_fail_verb: ?[]const u8 = null;
var s6_calls: usize = 0;
var s6_installs: usize = 0;
/// The `s6-rc -u|-d` calls made, in order: 'u' or 'd'.
var s6_changes: std.ArrayList(u8) = .empty;

fn s6Runner(allocator: std.mem.Allocator, argv: []const []const u8) anyerror!std.process.RunResult {
    s6_calls += 1;
    const verb = argv[0];
    if (s6_spawn_fail_verb) |failing| {
        if (std.mem.eql(u8, verb, failing)) return error.FileNotFound;
    }
    if (std.mem.eql(u8, verb, "s6-rc-set-install")) s6_installs += 1;
    if (std.mem.eql(u8, verb, "s6-rc") and argv.len > 3) {
        if (std.mem.eql(u8, argv[3], "-u")) try s6_changes.append(std.testing.allocator, 'u');
        if (std.mem.eql(u8, argv[3], "-d")) try s6_changes.append(std.testing.allocator, 'd');
    }
    var code: u8 = 0;
    if (s6_fail_verb) |failing| {
        const arg_matches = if (s6_fail_arg) |wanted| for (argv[1..]) |arg| {
            if (std.mem.eql(u8, arg, wanted)) break true;
        } else false else true;
        if (std.mem.eql(u8, verb, failing) and arg_matches) code = 1;
    }
    const out: []const u8 = if (std.mem.eql(u8, verb, "s6-rc-set-status"))
        "current/always\n"
    else if (std.mem.eql(u8, verb, "s6-rc-db") and argv.len > 3 and std.mem.eql(u8, argv[3], "type"))
        "longrun\n"
    else if (std.mem.eql(u8, verb, "s6-rc-db"))
        "dep-one\ns6rc-oneshot-runner\ndep-two\n"
    else if (std.mem.eql(u8, verb, "s6-rc"))
        "svc-a\nsvc-b\n"
    else if (std.mem.eql(u8, verb, "s6-svstat"))
        "up (pid 1) 5 seconds\n"
    else
        "output\n";
    const stdout = try allocator.dupe(u8, out);
    errdefer allocator.free(stdout);
    const stderr = try allocator.dupe(u8, if (code != 0) "refused\n" else "note\n");
    return .{ .term = .{ .exited = code }, .stdout = stdout, .stderr = stderr };
}

const S6Fixture = struct {
    env: *@import("test_helpers.zig").TestEnv,
    pkg_dir: []const u8,
    admin_dir: []const u8,

    fn init() !S6Fixture {
        const th = @import("test_helpers.zig");
        const env = try th.createTestEnv();
        const a = env.ctx.allocator;
        var cfg = mere.config.Config.init(&env.ctx, a);
        cfg.init_provider = .s6rc;
        env.ctx.configuration = cfg;
        const pkg_dir = try std.fs.path.join(a, &.{ env.path, "pkg.s" });
        const admin_dir = try std.fs.path.join(a, &.{ env.path, "admin.s" });
        try path_mod.ensureDirExists(pkg_dir);
        try path_mod.ensureDirExists(admin_dir);
        s6rc.setSourceDirsForTest(pkg_dir, admin_dir);
        s6rc.setRunnerForTest(s6Runner);
        s6_fail_verb = null;
        s6_fail_arg = null;
        s6_spawn_fail_verb = null;
        s6_calls = 0;
        s6_installs = 0;
        s6_changes.clearRetainingCapacity();
        return .{ .env = env, .pkg_dir = pkg_dir, .admin_dir = admin_dir };
    }

    fn deinit(self: *S6Fixture) void {
        s6_changes.clearAndFree(std.testing.allocator);
        s6rc.setRunnerForTest(null);
        s6rc.setSourceDirsForTest(null, null);
        const a = self.env.ctx.allocator;
        a.free(self.pkg_dir);
        a.free(self.admin_dir);
        self.env.cleanup();
        std.testing.allocator.destroy(self.env);
    }

    fn service(self: *S6Fixture, dir: []const u8, name: []const u8) !void {
        const full = try std.fs.path.join(self.env.ctx.allocator, &.{ dir, name });
        defer self.env.ctx.allocator.free(full);
        try path_mod.ensureDirExists(full);
    }
};

test "s6rc ensureRepo releases command output when the repository already exists" {
    var fx = try S6Fixture.init();
    defer fx.deinit();
    try s6rc.ensureRepo(&fx.env.ctx);
    try std.testing.expect(s6_calls > 0);
}

test "s6rc ensureRepo releases command output when the repository must be created" {
    var fx = try S6Fixture.init();
    defer fx.deinit();
    s6_fail_verb = "s6-rc-repo-list";
    try s6rc.ensureRepo(&fx.env.ctx);
}

test "s6rc start goes ahead with the installed database when it cannot be updated, and says so" {
    var fx = try S6Fixture.init();
    defer fx.deinit();
    var capture = mere.install.test_support.CaptureEmitter.init(std.testing.allocator);
    defer capture.deinit();
    fx.env.ctx.custom_emitter = &capture.emitter;
    defer fx.env.ctx.custom_emitter = null;

    s6_fail_verb = "s6-rc-repo-sync";
    try start(&fx.env.ctx, "alpha");
    try std.testing.expectEqualStrings("u", s6_changes.items);
    try std.testing.expect(capture.contains("could not bring the s6-rc live database up to date"));
    try std.testing.expect(capture.contains("alpha"));
    // The refresh's failure was handled, so no record of it is left behind.
    try std.testing.expect(fx.env.ctx.diagnostic_context == null);

    // Nothing is said when the update works.
    capture.clear();
    s6_fail_verb = null;
    try stop(&fx.env.ctx, "alpha");
    try std.testing.expect(!capture.contains("could not bring"));
}

test "s6rc ensureInstalled still commits and installs when syncing fails, and installs only after a commit" {
    var fx = try S6Fixture.init();
    defer fx.deinit();

    s6_fail_verb = "s6-rc-repo-sync";
    try std.testing.expectError(error.ProcessFailed, s6rc.ensureInstalled(&fx.env.ctx));
    try std.testing.expectEqual(@as(usize, 1), s6_installs);

    s6_installs = 0;
    s6_fail_verb = "s6-rc-set-commit";
    try std.testing.expectError(error.ProcessFailed, s6rc.ensureInstalled(&fx.env.ctx));
    try std.testing.expectEqual(@as(usize, 0), s6_installs);
}

test "s6rc commands record a command that fails or cannot be run, and ensureInstalled keeps the first" {
    var fx = try S6Fixture.init();
    defer fx.deinit();

    s6_fail_verb = "s6-rc-set-commit";
    try std.testing.expectError(error.ProcessFailed, s6rc.ensureInstalled(&fx.env.ctx));
    try errors.expectExplained(&fx.env.ctx, error.ProcessFailed, .{ .subject = "s6-rc-set-commit", .details = "exited with status 1" });

    // Syncing fails first and committing after it: the failure returned is
    // the sync's, and so is its record.
    s6_spawn_fail_verb = "s6-rc-repo-sync";
    try std.testing.expectError(error.ProcessFailed, s6rc.ensureInstalled(&fx.env.ctx));
    try errors.expectExplained(&fx.env.ctx, error.ProcessFailed, .{ .subject = "s6-rc-repo-sync", .details = "could not run it (FileNotFound)" });
}

test "s6rc logs tell an absent log from one that cannot be read" {
    var fx = try S6Fixture.init();
    defer fx.deinit();
    log_root_override = fx.env.path;
    defer log_root_override = null;
    const a = fx.env.ctx.allocator;

    try std.testing.expectError(error.NoLogDirectory, readLogs(&fx.env.ctx, "alpha"));

    const log_dir = try std.fs.path.join(a, &.{ fx.env.path, "alpha" });
    defer a.free(log_dir);
    try path_mod.ensureDirExists(log_dir);
    try std.testing.expectError(error.NoLogFile, readLogs(&fx.env.ctx, "alpha"));

    // `current` exists but cannot be read as a log: this is found before
    // the pipeline, whose exit status would not show it.
    const current = try std.fs.path.join(a, &.{ log_dir, "current" });
    defer a.free(current);
    try path_mod.ensureDirExists(current);
    try std.testing.expectError(error.FileSystem, readLogs(&fx.env.ctx, "alpha"));
    try errors.expectExplained(&fx.env.ctx, error.FileSystem, .{ .subject = current });
    try std.testing.expectEqual(@as(usize, 0), s6_calls);

    try std.Io.Dir.deleteDirAbsolute(path_mod.currentIo(), current);
    var file = try std.Io.Dir.createFileAbsolute(path_mod.currentIo(), current, .{});
    try file.writeStreamingAll(path_mod.currentIo(), "@4000 started\n");
    file.close(path_mod.currentIo());
    const content = try readLogs(&fx.env.ctx, "alpha");
    defer a.free(content);
    try std.testing.expectEqualStrings("output\n", content);
}

test "s6rc restart fails when the service cannot be taken down, instead of reporting a restart" {
    var fx = try S6Fixture.init();
    defer fx.deinit();
    s6_fail_verb = "s6-rc";
    s6_fail_arg = "-d";
    try std.testing.expectError(error.ProcessFailed, restart(&fx.env.ctx, "alpha"));
    try std.testing.expectEqualStrings("d", s6_changes.items);
}

test "s6rc status, list and lifecycle commands release their output" {
    var fx = try S6Fixture.init();
    defer fx.deinit();
    try fx.service(fx.pkg_dir, "alpha");
    try fx.service(fx.pkg_dir, "beta");
    try fx.service(fx.admin_dir, "beta");

    var detail = try status(&fx.env.ctx, "alpha");
    detail.deinit(fx.env.ctx.allocator);

    const entries = try list(&fx.env.ctx);
    freeList(&fx.env.ctx, entries);

    try start(&fx.env.ctx, "alpha");
    try stop(&fx.env.ctx, "alpha");
    try restart(&fx.env.ctx, "alpha");
    try reload(&fx.env.ctx, "alpha");
    try enable(&fx.env.ctx, "alpha");
    try disable(&fx.env.ctx, "alpha");
}

test "s6rc list releases every name when a query fails part way" {
    var fx = try S6Fixture.init();
    defer fx.deinit();
    try fx.service(fx.pkg_dir, "alpha");
    try fx.service(fx.pkg_dir, "beta");
    try fx.service(fx.admin_dir, "beta");
    // A refused command is a normal answer for the list queries, so they all
    // tolerate it; the listing must still free what it scanned.
    s6_fail_verb = "s6-rc-set-status";
    const entries = try list(&fx.env.ctx);
    freeList(&fx.env.ctx, entries);
}

test "s6rc scan releases its allocations on every failure point" {
    var fx = try S6Fixture.init();
    defer fx.deinit();
    try fx.service(fx.pkg_dir, "alpha");
    try fx.service(fx.pkg_dir, "beta");
    try fx.service(fx.admin_dir, "beta");
    try fx.service(fx.admin_dir, "gamma");
    try std.testing.checkAllAllocationFailures(std.testing.allocator, sweepS6Scan, .{});
}

fn sweepS6Scan(allocator: std.mem.Allocator) s6rc.ScanError!void {
    var base = mere.Context.init(std.testing.allocator, null);
    defer base.deinit();
    var ctx = base;
    ctx.allocator = allocator;
    defer if (ctx.diag_arena) |*arena| arena.deinit();
    const names = try s6rc.scanSourceNames(&ctx);
    for (names) |name| allocator.free(name);
    allocator.free(names);
}

// Fail each allocation made through the facade in turn. The context is built on
// a reliable allocator; only the allocator the operation uses is made to fail.

fn sweepFacade(allocator: std.mem.Allocator, root: []const u8, provider: mere.config.InitProvider) error{OutOfMemory}!void {
    var base = mere.Context.init(std.testing.allocator, root);
    defer base.deinit();
    var cfg = mere.config.Config.init(&base, std.testing.allocator);
    cfg.init_provider = provider;
    base.configuration = cfg;
    var ctx = base;
    ctx.allocator = allocator;

    const entries = list(&ctx) catch return error.OutOfMemory;
    freeList(&ctx, entries);

    var detail = status(&ctx, "alpha") catch return error.OutOfMemory;
    detail.deinit(ctx.allocator);
}

test "s6rc list and status release their allocations on every failure point" {
    var fx = try S6Fixture.init();
    defer fx.deinit();
    try fx.service(fx.pkg_dir, "alpha");
    try fx.service(fx.pkg_dir, "beta");
    try fx.service(fx.admin_dir, "beta");
    try std.testing.checkAllAllocationFailures(std.testing.allocator, sweepFacade, .{ fx.env.path, .s6rc });
}

test "dinit list and status release their allocations on every failure point" {
    var fx = try DinitFixture.init();
    defer fx.deinit();
    try fx.write(fx.pkg_dir, "alpha", "type = process\ncommand = /bin/true\n");
    try fx.write(fx.pkg_dir, "beta", "type = process\ncommand = /bin/true\n# mere: essential = true\n");
    try fx.write(fx.admin_dir, "beta", "type = process\ncommand = /bin/other\n");
    try std.testing.checkAllAllocationFailures(std.testing.allocator, sweepFacade, .{ fx.env.path, .dinit });
}
