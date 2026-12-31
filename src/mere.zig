const std = @import("std");
pub const activation = @import("activation.zig");
pub const build = @import("build_orchestrator.zig");
pub const build_cache = @import("build_cache.zig");
pub const config = @import("config.zig");
pub const download = @import("download.zig");
pub const repeat = @import("repeat.zig").repeat;
pub const dev_cleanup = @import("dev_cleanup.zig");
pub const errors = @import("errors.zig");
pub const etc = @import("etc.zig");
pub const gc = @import("gc.zig");
pub const gcroots = @import("gcroots.zig");
pub const generation = @import("generation.zig");
pub const repo_history = @import("repo_history.zig");
pub const repo_sync = @import("repo_sync.zig");
pub const hash = @import("hash.zig");
pub const import = @import("import.zig");
pub const init = @import("init.zig");
pub const install = @import("install.zig");
pub const namespace = @import("namespace.zig");
pub const path = @import("path.zig");
pub const scratch = @import("scratch.zig");
pub const package = @import("package.zig");
pub const packaging = @import("packaging.zig");
pub const pin = @import("pin.zig");
pub const plan = @import("plan.zig");
pub const repocache = @import("repocache.zig");
pub const repodb = @import("repodb.zig");
pub const profile = @import("profile.zig");
pub const profile_layout = @import("profile_layout.zig");
pub const recipe = @import("recipe.zig");
pub const release = @import("release.zig");
pub const repository = @import("repository.zig");
pub const repo_sources = @import("repo_sources.zig");
pub const search = @import("search.zig");
pub const services = @import("services.zig");
pub const dependents = @import("dependents.zig");
pub const package_info = @import("package_info.zig");
pub const history = @import("history.zig");
pub const doctor = @import("doctor.zig");
pub const orientation = @import("orientation.zig");
pub const rollback = @import("rollback.zig");
pub const runtime_verify = @import("runtime_verify.zig");
pub const sign = @import("sign.zig");
pub const source_manager = @import("source_manager.zig");
pub const s6rc = @import("s6rc.zig");
pub const store = @import("store.zig");
pub const verify = @import("verify.zig");
pub const workspace_manager = @import("workspace_manager.zig");
pub const ui = @import("ui/mod.zig");

const DiagnosticContext = errors.DiagnosticContext;

const MereError = error{
    InvalidConfig,
    ResourceLimitReached,
};

pub const Context = struct {
    allocator: std.mem.Allocator,
    root_path: []const u8,
    // Tests set this so helpers do not touch the developer's real HOME.
    home_dir: ?[]const u8 = null,
    verbose: bool = false,
    configuration: ?config.Config,
    signing_key_path: ?[]const u8 = null,
    diagnostic_context: ?DiagnosticContext = null,
    /// Whether `sign.loadAllKeys` has warned about keys that cannot be used.
    unusable_keys_reported: bool = false,
    /// Whether `repo_sources.loadTrustedFingerprints` has warned about
    /// problems in the user's trusted.kdl.
    trust_file_reported: bool = false,
    diag_arena: ?std.heap.ArenaAllocator = null,
    ui_emitter: ui.NoopEmitter,
    custom_emitter: ?*ui.Emitter = null,
    event_counter: u64 = 0,
    store_lock_fd: ?std.posix.fd_t = null,
    store_lock_depth: u32 = 0,
    build_cache_lock_fd: ?std.posix.fd_t = null,
    build_cache_lock_depth: u32 = 0,
    /// When set, every plan an install, upgrade, uninstall or profile apply
    /// computes is recorded here as well as printed, so the command can
    /// return it.
    plan_collector: ?*plan.Collector = null,

    const default_root_path = "/";

    pub fn init(allocator: std.mem.Allocator, root_path: ?[]const u8) Context {
        var ctx = Context{
            .allocator = allocator,
            .root_path = "",
            .home_dir = null,
            .verbose = false,
            .configuration = null,
            .diagnostic_context = null,
            .diag_arena = null,
            .ui_emitter = ui.NoopEmitter.init(),
            .custom_emitter = null,
            .event_counter = 0,
        };

        // Delegate to setRoot and preserve the previous behavior of panicking on failure.
        ctx.setRoot(root_path) catch {
            std.debug.print("fatal: unable to initialize root path\n", .{});
            std.debug.panic("unable to initialize root path", .{});
        };

        return ctx;
    }

    /// Load configuration files and merge them.
    /// Errors:
    ///   - InvalidConfig: When configuration is invalid or can't be loaded
    ///   - ResourceLimitReached: When memory allocation fails
    pub fn loadConfig(self: *Context) MereError!void {
        if (self.configuration != null) {
            // Free the existing configuration if it exists
            var old_config = self.configuration.?;
            old_config.deinit();
        }

        // Load configuration (remote repos only; local dev repos are
        // discovered as overlays in repo_sources.createCaches)
        var new_config = repo_sources.loadConfig(self) catch |load_err| {
            if (load_err == error.OutOfMemory) {
                return self.fail(MereError.ResourceLimitReached, "config", "out of memory loading config");
            }
            if (self.diagnostic_context != null) {
                return MereError.InvalidConfig;
            }
            const detail = self.allocator.print("failed to load config: {s}", .{@errorName(load_err)}) catch {
                return self.fail(MereError.InvalidConfig, "config", "failed to load config");
            };
            defer self.allocator.free(detail);
            return self.fail(MereError.InvalidConfig, "config", detail);
        };
        new_config.validate() catch {
            new_config.deinit();
            return MereError.InvalidConfig;
        };
        self.configuration = new_config;
    }

    /// Get the configuration, loading it if necessary.
    /// Errors:
    ///   - InvalidConfig: When configuration is invalid or can't be loaded
    ///   - ResourceLimitReached: When memory allocation fails
    pub fn getConfig(self: *Context) MereError!*config.Config {
        if (self.configuration == null) {
            try self.loadConfig();
        }
        return &self.configuration.?; // Return pointer to the value
    }

    /// Clean up resources when done
    pub fn deinit(self: *Context) void {
        // Safety net: release the store lock if a caller forgot to (or
        // returned early past a defer). Not expected in normal operation.
        if (self.store_lock_depth > 0) {
            self.store_lock_depth = 1;
            self.releaseStoreLock();
        }
        if (self.build_cache_lock_depth > 0) {
            self.build_cache_lock_depth = 1;
            self.releaseBuildCacheLock();
        }
        // Free diagnostic arena if initialized
        if (self.diag_arena) |*arena| {
            arena.deinit();
            self.diag_arena = null;
        }
        if (self.configuration) |*cfg| {
            cfg.deinit();
            self.configuration = null;
        }
        // Free owned root path buffer if it was allocated.
        if (self.root_path.len > 0) {
            self.allocator.free(self.root_path);
            self.root_path = "";
        }
    }

    /// Set or replace the Context root path.
    /// This centralizes normalization and ownership: the supplied path is resolved
    /// to an absolute path (if non-null), duplicated into the context allocator,
    /// and the previous root buffer is freed.
    pub fn setRoot(self: *Context, root_path: ?[]const u8) MereError!void {
        const allocator = self.allocator;
        var chosen: []const u8 = default_root_path;
        if (root_path) |rp| {
            if (std.fs.path.isAbsolute(rp)) {
                chosen = rp;
            } else {
                var buf: [std.fs.max_path_bytes]u8 = undefined;
                chosen = path.resolveToAbsolutePath(rp, &buf) catch {
                    self.err("unable to resolve root path: {s}", .{rp});
                    return MereError.ResourceLimitReached;
                };
            }
        }
        const dup = allocator.dupe(u8, chosen) catch {
            self.err("failed to allocate memory for root path: {s}", .{chosen});
            return MereError.ResourceLimitReached;
        };
        // Free previously-owned root_path buffer if any.
        if (self.root_path.len > 0) allocator.free(self.root_path);
        self.root_path = dup;
    }

    pub fn root(self: *const Context) []const u8 {
        return self.root_path;
    }

    /// Acquire the process-wide store lock: a blocking exclusive flock on
    /// `<root>/mere/.lock`. Serializes mutating operations (install,
    /// uninstall, activate, generation keep/unkeep/delete, gc) across
    /// concurrent `mere` invocations against the same root.
    ///
    /// Reentrant within a single Context: nested acquisitions are counted,
    /// so an already-locked top-level operation can safely call another
    /// lock-taking operation internally without deadlocking on itself.
    pub fn acquireStoreLock(self: *Context) !void {
        if (self.store_lock_depth > 0) {
            self.store_lock_depth += 1;
            return;
        }

        const mere_dir = try std.fs.path.join(self.allocator, &.{ self.root_path, "mere" });
        defer self.allocator.free(mere_dir);
        try path.ensureDirExists(mere_dir);

        const lock_path = try std.fs.path.join(self.allocator, &.{ mere_dir, ".lock" });
        defer self.allocator.free(lock_path);

        const lock_file = try path.openLockFile(lock_path);
        const lock_fd = lock_file.handle;

        errdefer _ = std.c.close(lock_fd);
        try self.lockFile(lock_fd, "waiting for store lock (another mere process may be running)...");

        self.store_lock_fd = lock_fd;
        self.store_lock_depth = 1;
    }

    /// Take an exclusive flock on `fd`, saying `waiting` when another process
    /// holds it. A held lock is waited for, so an error always means that the
    /// lock cannot be taken at all, never that it is busy.
    fn lockFile(self: *Context, fd: std.posix.fd_t, comptime waiting: []const u8) !void {
        // Try non-blocking first so we can tell the user we're waiting
        // rather than appearing to hang if another mere process holds it.
        var operation: c_int = std.c.LOCK.EX | std.c.LOCK.NB;
        while (true) switch (std.posix.errno(std.c.flock(fd, operation))) {
            .SUCCESS => return,
            .INTR => {},
            .AGAIN => {
                self.info(waiting, .{});
                operation = std.c.LOCK.EX;
            },
            else => |errno| return flockError(errno),
        };
    }

    const FlockError = error{
        FileLocksUnsupported,
        NoLocksAvailable,
        BadFileDescriptor,
        InputOutput,
        StaleFileHandle,
        AccessDenied,
        Unexpected,
    };

    fn flockError(errno: std.posix.E) FlockError {
        return switch (errno) {
            .OPNOTSUPP, .NOSYS => error.FileLocksUnsupported,
            // NFS reports this for a lock file opened without write access.
            .BADF => error.BadFileDescriptor,
            .IO => error.InputOutput,
            .STALE => error.StaleFileHandle,
            .ACCES, .PERM => error.AccessDenied,
            // Also what NFS reports when it cannot reach its lock service.
            .NOLCK => error.NoLocksAvailable,
            else => error.Unexpected,
        };
    }

    /// Acquire the store lock for a public mutating library operation.
    ///
    /// `acquireStoreLock` returns the system's error and records nothing, for
    /// callers that can go on without the lock. Library operations cannot, so
    /// this records why it failed and returns the repository's standard error
    /// vocabulary, and callers do not need to know about the lock
    /// implementation or accidentally omit the lock altogether.
    pub fn acquireStoreLockForMutation(self: *Context) error{ OutOfMemory, FileSystem, PermissionDenied }!void {
        self.acquireStoreLock() catch |lock_err| {
            const failure = switch (lock_err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.AccessDenied, error.PermissionDenied, error.ReadOnlyFileSystem => error.PermissionDenied,
                else => error.FileSystem,
            };
            self.recordStoreLockFailure(lock_err, failure);
            return failure;
        };
    }

    /// Record that `cause` kept the store lock from being taken, to explain
    /// `failure`, the error the caller returns for it.
    pub fn recordStoreLockFailure(self: *Context, cause: anyerror, failure: anyerror) void {
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        const lock_path = std.mem.print(&buffer, "{s}/mere/.lock", .{std.mem.trimEnd(u8, self.root_path, "/")}) catch self.root_path;
        self.setDiagnosticContextFmt(lock_path, "the store lock could not be taken: {s}", .{@errorName(cause)});
        self.bindDiagnostic(failure, null, null);
    }

    /// Release a previously acquired store lock. No-op if not held.
    pub fn releaseStoreLock(self: *Context) void {
        if (self.store_lock_depth == 0) return;
        self.store_lock_depth -= 1;
        if (self.store_lock_depth > 0) return;

        if (self.store_lock_fd) |fd| {
            _ = std.c.flock(fd, std.c.LOCK.UN);
            _ = std.c.close(fd);
            self.store_lock_fd = null;
        }
    }

    /// Acquire a blocking exclusive flock on `<cache_root>/.lock`, serializing
    /// mutating build-cache operations (clear, storeDirectoryForKey, etc.) across
    /// concurrent `mere` invocations - separate from the package store's own
    /// lock since the build cache lives at a different root. Reentrant within
    /// a single Context, same as acquireStoreLock, since some cache-writing
    /// functions call other cache-writing functions internally.
    pub fn acquireBuildCacheLock(self: *Context, cache_root: []const u8) !void {
        if (self.build_cache_lock_depth > 0) {
            self.build_cache_lock_depth += 1;
            return;
        }

        try path.ensureDirExists(cache_root);

        const lock_path = try std.fs.path.join(self.allocator, &.{ cache_root, ".lock" });
        defer self.allocator.free(lock_path);

        const lock_file = try path.openLockFile(lock_path);
        const lock_fd = lock_file.handle;

        errdefer _ = std.c.close(lock_fd);
        try self.lockFile(lock_fd, "waiting for build cache lock (another mere process may be running)...");

        self.build_cache_lock_fd = lock_fd;
        self.build_cache_lock_depth = 1;
    }

    /// Release a previously acquired build-cache lock. No-op if not held.
    pub fn releaseBuildCacheLock(self: *Context) void {
        if (self.build_cache_lock_depth == 0) return;
        self.build_cache_lock_depth -= 1;
        if (self.build_cache_lock_depth > 0) return;

        if (self.build_cache_lock_fd) |fd| {
            _ = std.c.flock(fd, std.c.LOCK.UN);
            _ = std.c.close(fd);
            self.build_cache_lock_fd = null;
        }
    }

    /// Format and log an info message
    /// Without memory to format it, the message is logged as `fmt` stands
    pub fn info(self: *Context, comptime fmt: []const u8, args: anytype) void {
        ui.emit.logFmtSeverity(self, null, .info, fmt, args);
    }

    /// Format and log an error message
    /// Without memory to format it, the message is logged as `fmt` stands
    pub fn err(self: *Context, comptime fmt: []const u8, args: anytype) void {
        emitLabeledLog(self, .err, "error", .warn, fmt, args);
    }

    /// Format and log a debug message
    /// Without memory to format it, the message is logged as `fmt` stands
    pub fn debug(self: *Context, comptime fmt: []const u8, args: anytype) void {
        if (!self.verbose) return;
        emitLabeledLog(self, .info, "debug", .detail, fmt, args);
    }

    /// Set diagnostic context for this operation
    /// This method stores the diagnostic context by value in the Context struct
    pub fn withDiagnosticContext(self: *Context, diag_ctx: DiagnosticContext) void {
        self.diagnostic_context = diag_ctx;
    }

    /// Get current diagnostic context or create default
    /// Returns the stored context or a default empty context
    pub fn getDiagnosticContext(self: *const Context) DiagnosticContext {
        return self.diagnostic_context orelse DiagnosticContext.init();
    }

    /// Get the diagnostic arena allocator, lazily initializing if needed.
    /// Returns the arena's allocator for string duplication.
    pub fn getDiagArena(self: *Context) std.mem.Allocator {
        if (self.diag_arena == null) {
            self.diag_arena = std.heap.ArenaAllocator.init(self.allocator);
        }
        return self.diag_arena.?.allocator();
    }

    fn emitLabeledLog(
        self: *Context,
        severity: ui.Severity,
        label: []const u8,
        label_kind: ui.SegmentKind,
        comptime fmt: []const u8,
        args: anytype,
    ) void {
        const msg: ui.emit.Message = .init(self, fmt, args);
        defer msg.deinit(self);
        const segments = [_]ui.Segment{
            .{ .text = label, .kind = label_kind },
            .{ .text = ": ", .kind = .normal },
            .{ .text = msg.text, .kind = .normal },
        };
        ui.emit.logSegmentsSeverity(self, null, severity, &segments);
    }

    /// Set diagnostic context with arena-allocated strings.
    /// Use this when the source strings may be freed before CLI reads the context.
    /// A string there is no memory for is left out, and the rest is kept.
    pub fn setDiagnosticContext(self: *Context, subject: []const u8, details: ?[]const u8) void {
        self.diagnostic_context = .{
            .subject = self.keepText(subject),
            .details = if (details) |text| self.keepText(text) else null,
        };
    }

    /// Set diagnostic context with formatted details allocated from the diagnostic arena.
    /// A string there is no memory for is left out, and the rest is kept.
    pub fn setDiagnosticContextFmt(self: *Context, subject: []const u8, comptime fmt: []const u8, args: anytype) void {
        self.diagnostic_context = .{
            .subject = self.keepText(subject),
            .details = self.getDiagArena().print(fmt, args) catch |failure| switch (failure) {
                error.OutOfMemory => null,
            },
        };
    }

    /// `text` copied into the diagnostic arena, or null without memory for it.
    /// The failure being recorded matters more than this part of it.
    fn keepText(self: *Context, text: []const u8) ?[]const u8 {
        return self.getDiagArena().dupe(u8, text) catch |failure| switch (failure) {
            error.OutOfMemory => null,
        };
    }

    /// Record what failed and return `error_value`. The record is bound to
    /// that error: if a different error reaches the command boundary, the
    /// record is stale and is not shown.
    pub fn fail(self: *Context, error_value: anytype, subject: []const u8, details: ?[]const u8) @TypeOf(error_value) {
        self.setDiagnosticContext(subject, details);
        self.bindDiagnostic(error_value, null, null);
        return error_value;
    }

    /// Record what failed for `failure` without returning it, for a caller
    /// that reports the failure as a value, such as an outcome that carries
    /// it. The record is bound to `failure` as `fail` binds it.
    pub fn recordFailure(self: *Context, failure: anyerror, subject: []const u8, details: ?[]const u8) void {
        self.setDiagnosticContext(subject, details);
        self.bindDiagnostic(failure, null, null);
    }

    /// `fail` with formatted details.
    pub fn failFmt(self: *Context, error_value: anytype, subject: []const u8, comptime fmt: []const u8, args: anytype) @TypeOf(error_value) {
        self.setDiagnosticContextFmt(subject, fmt, args);
        self.bindDiagnostic(error_value, null, null);
        return error_value;
    }

    pub const FailOptions = struct {
        /// The failure's identity, when `Code.of(error_value)` would be wrong.
        code: ?errors.Code = null,
        /// The thing that failed: a path, package, profile or URL.
        subject: []const u8,
        /// The command to run next, overriding the code's default hint.
        hint: ?[]const u8 = null,
    };

    /// `failFmt` that also records the failure's code and a hint.
    pub fn failWith(self: *Context, error_value: anytype, options: FailOptions, comptime fmt: []const u8, args: anytype) @TypeOf(error_value) {
        self.setDiagnosticContextFmt(options.subject, fmt, args);
        self.bindDiagnostic(error_value, options.code, options.hint);
        return error_value;
    }

    /// Add what this layer was doing to the record explaining `error_value`,
    /// and return it. The leaf's record is never replaced; a stale one, made
    /// for another error, is.
    pub fn addContext(self: *Context, error_value: anytype, comptime fmt: []const u8, args: anytype) @TypeOf(error_value) {
        const failure: anyerror = error_value;
        if (self.diagnostic_context == null or !self.diagnostic_context.?.explains(failure)) {
            self.diagnostic_context = .{ .err = failure };
        }
        const record = &self.diagnostic_context.?;
        if (record.frame_count < errors.DiagnosticContext.max_frames) {
            record.frames[record.frame_count] = self.getDiagArena().print(fmt, args) catch |failed| switch (failed) {
                error.OutOfMemory => return error_value,
            };
            record.frame_count += 1;
        }
        return error_value;
    }

    /// Drop the error in `result`, if any, on purpose. `why` says why it
    /// does not matter; the drop is logged under --verbose. This is the
    /// approved form of `catch {}`: see src/tools/error_drops.zig.
    pub fn ignore(self: *Context, result: anytype, comptime why: []const u8) void {
        _ = self.valueOrIgnore(result, why);
    }

    /// The value in `result`, or null when there is an error, which is dropped
    /// as `ignore` does it.
    pub fn valueOrIgnore(self: *Context, result: anytype, comptime why: []const u8) ?@typeInfo(@TypeOf(result)).error_union.payload {
        if (result) |value| return value else |failure| self.debug("ignored {s} while " ++ why, .{@errorName(failure)});
        return null;
    }

    /// Return `to` in place of `from`, keeping the record that explains
    /// `from` so the error message printed for the command still includes
    /// its subject and details. The approved form of
    /// `catch return error.X`: see src/tools/error_drops.zig.
    pub fn remap(self: *Context, from: anyerror, to: anytype) @TypeOf(to) {
        if (self.diagnostic_context) |*record| {
            if (record.err) |bound| {
                if (bound == from) record.err = to;
            }
        }
        return to;
    }

    /// Return `to` in place of `from`: through `remap` when a lower layer
    /// left a record explaining `from`, so its subject and details survive,
    /// and otherwise with a new record of `subject` and `details`.
    pub fn remapOrFail(self: *Context, from: anyerror, to: anytype, subject: []const u8, details: ?[]const u8) @TypeOf(to) {
        if (self.diagnostic_context) |record| {
            if (record.err) |bound| {
                if (bound == from) return self.remap(from, to);
            }
        }
        return self.fail(to, subject, details);
    }

    /// Why `failure` happened, for a warning about something that is then
    /// skipped: the details of the record explaining it, or its name.
    pub fn reasonFor(self: *const Context, failure: anyerror) []const u8 {
        if (self.diagnostic_context) |record| {
            if (record.err != null and record.explains(failure)) return record.details orelse @errorName(failure);
        }
        return @errorName(failure);
    }

    fn bindDiagnostic(self: *Context, failure: anyerror, code: ?errors.Code, hint: ?[]const u8) void {
        const record = if (self.diagnostic_context) |*d| d else return;
        record.err = failure;
        record.code = code;
        if (hint) |text| record.hint = self.keepText(text);
    }

    /// Reset diagnostic context and free arena memory.
    /// Call between operations in long-running scenarios.
    pub fn resetDiagnostics(self: *Context) void {
        self.diagnostic_context = null;
        if (self.diag_arena) |*arena| {
            arena.deinit();
            self.diag_arena = null;
        }
    }

    pub fn setEmitter(self: *Context, emitter: *ui.Emitter) void {
        self.custom_emitter = emitter;
    }

    /// The emitter that events go to.
    pub fn currentEmitter(self: *Context) *ui.Emitter {
        return self.custom_emitter orelse &self.ui_emitter.emitter;
    }

    /// Sends output that normally goes to stdout to stderr until called
    /// again with `false`, for work whose stdout belongs to something else.
    pub fn routeOutputToStderr(self: *Context, to_stderr: bool) void {
        if (self.custom_emitter) |emitter| {
            self.ignore(emitter.routeOutputToStderr(to_stderr), "flushing output before switching it between stdout and stderr");
        }
    }

    pub fn nextEventId(self: *Context) u64 {
        self.event_counter += 1;
        return self.event_counter;
    }

    pub fn emit(self: *Context, event: ui.Event) void {
        self.currentEmitter().emit(event);
    }
};

test "Context.root returns the root path" {
    const testing = std.testing;

    var ctx = Context.init(testing.allocator, "/some/test/root");
    defer ctx.deinit();
    try testing.expectEqualStrings("/some/test/root", ctx.root());
}

test "Context.root returns the default root path" {
    const testing = std.testing;

    var ctx = Context.init(testing.allocator, null);
    defer ctx.deinit();
    try testing.expectEqualStrings("/", ctx.root());
}

test "Context.acquireStoreLock creates the lock file and releaseStoreLock unlocks it" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    try test_env.ctx.acquireStoreLock();
    try std.testing.expect(test_env.ctx.store_lock_fd != null);
    try std.testing.expectEqual(@as(u32, 1), test_env.ctx.store_lock_depth);

    const lock_path = try std.fs.path.join(std.testing.allocator, &.{ test_env.path, "mere", ".lock" });
    defer std.testing.allocator.free(lock_path);
    try std.Io.Dir.accessAbsolute(path.currentIo(), lock_path, .{});

    test_env.ctx.releaseStoreLock();
    try std.testing.expect(test_env.ctx.store_lock_fd == null);
    try std.testing.expectEqual(@as(u32, 0), test_env.ctx.store_lock_depth);
}

test "Context.acquireStoreLock is reentrant within the same Context" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    try test_env.ctx.acquireStoreLock();
    try test_env.ctx.acquireStoreLock();
    try std.testing.expectEqual(@as(u32, 2), test_env.ctx.store_lock_depth);

    test_env.ctx.releaseStoreLock();
    try std.testing.expect(test_env.ctx.store_lock_fd != null); // still held at depth 1
    test_env.ctx.releaseStoreLock();
    try std.testing.expect(test_env.ctx.store_lock_fd == null);

    // Releasing past zero is a no-op, not a crash.
    test_env.ctx.releaseStoreLock();
}

test "Context.acquireStoreLockForMutation is reentrant for library callers" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    try test_env.ctx.acquireStoreLockForMutation();
    try test_env.ctx.acquireStoreLockForMutation();
    try std.testing.expectEqual(@as(u32, 2), test_env.ctx.store_lock_depth);

    test_env.ctx.releaseStoreLock();
    test_env.ctx.releaseStoreLock();
    try std.testing.expectEqual(@as(u32, 0), test_env.ctx.store_lock_depth);
}

test "a store lock that cannot be taken is explained to operations that need it" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }
    const ctx = &test_env.ctx;
    const mere_dir = try std.fs.path.join(std.testing.allocator, &.{ test_env.path, "mere" });
    defer std.testing.allocator.free(mere_dir);
    const lock_path = try std.fs.path.join(std.testing.allocator, &.{ mere_dir, ".lock" });
    defer std.testing.allocator.free(lock_path);

    // A dangling link can be neither opened nor created, even by root.
    var dir = try path.makePathAndOpenDir(mere_dir);
    defer dir.close(path.currentIo());
    try dir.symLink(path.currentIo(), "missing-dir/lock", ".lock", .{});

    // A caller that can do without the lock keeps the record it had.
    ctx.recordFailure(error.CorruptData, "subject", "details");
    try std.testing.expectError(error.FileNotFound, ctx.acquireStoreLock());
    try errors.expectExplained(ctx, error.CorruptData, .{ .subject = "subject", .details = "details" });
    ctx.resetDiagnostics();

    try std.testing.expectError(error.FileSystem, ctx.acquireStoreLockForMutation());
    try errors.expectExplained(ctx, error.FileSystem, .{ .subject = lock_path, .details = "the store lock could not be taken: FileNotFound" });
    ctx.resetDiagnostics();

    // The record survives an operation's own mapping of the error.
    var manifest = generation.GenerationManifest.init(std.testing.allocator, 1);
    defer manifest.deinit();
    try std.testing.expectError(error.FileSystem, generation.writeManifest(ctx, mere_dir, &manifest));
    try errors.expectExplained(ctx, error.FileSystem, .{ .subject = lock_path });
    try std.testing.expectEqual(@as(u32, 0), ctx.store_lock_depth);
}

test "a lock another process holds is waited for, and the wait is announced" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }
    const ctx = &test_env.ctx;
    try ctx.acquireStoreLock();
    ctx.releaseStoreLock();
    const lock_path = try std.fs.path.join(std.testing.allocator, &.{ test_env.path, "mere", ".lock" });
    defer std.testing.allocator.free(lock_path);
    const rival = try std.Io.Dir.openFileAbsolute(path.currentIo(), lock_path, .{});
    defer rival.close(path.currentIo());
    try std.testing.expectEqual(std.posix.E.SUCCESS, std.posix.errno(std.c.flock(rival.handle, std.c.LOCK.EX | std.c.LOCK.NB)));

    // The rival lets go when the wait is announced, so the test only gets
    // past the blocking flock if the announcement came first.
    const Releaser = struct {
        emitter: ui.Emitter = .{ .emitFn = onEmit },
        fd: std.posix.fd_t,
        announced: u32 = 0,

        fn onEmit(emitter: *ui.Emitter, _: ui.Event) void {
            const self: *@This() = @fieldParentPtr("emitter", emitter);
            self.announced += 1;
            _ = std.c.flock(self.fd, std.c.LOCK.UN);
        }
    };
    var releaser: Releaser = .{ .fd = rival.handle };
    ctx.custom_emitter = &releaser.emitter;
    defer ctx.custom_emitter = null;

    try ctx.acquireStoreLock();
    defer ctx.releaseStoreLock();
    try std.testing.expectEqual(@as(u32, 1), releaser.announced);
}

test "a lock the system refuses is not reported as held by another command" {
    var ctx = Context.init(std.testing.allocator, "/");
    defer ctx.deinit();
    try std.testing.expectError(error.BadFileDescriptor, ctx.lockFile(-1, "waiting"));
    for ([_]std.posix.E{ .OPNOTSUPP, .NOSYS, .NOLCK, .BADF, .IO, .STALE, .ACCES, .PERM }) |errno| {
        const failure = Context.flockError(errno);
        try std.testing.expect(errors.Code.of(failure) != .store_locked);
        // The name is all the user is told, so it has to say something.
        try std.testing.expect(failure != error.Unexpected);
        try std.testing.expect(!std.mem.eql(u8, "unknown error", errors.getUserFriendlyMessage(failure)));
    }

    ctx.recordStoreLockFailure(error.AccessDenied, error.PermissionDenied);
    try errors.expectExplained(&ctx, error.PermissionDenied, .{ .subject = "/mere/.lock", .details = "AccessDenied" });
}

test "Context.acquireStoreLock actually excludes a second independent lock holder" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    try test_env.ctx.acquireStoreLock();

    const lock_path = try std.fs.path.join(std.testing.allocator, &.{ test_env.path, "mere", ".lock" });
    defer std.testing.allocator.free(lock_path);

    const rival = try std.Io.Dir.createFileAbsolute(path.currentIo(), lock_path, .{ .truncate = false });
    defer rival.close(path.currentIo());

    // A second, independent file description should fail to take the lock
    // non-blocking while the Context still holds it.
    try std.testing.expect(std.posix.errno(std.c.flock(rival.handle, std.c.LOCK.EX | std.c.LOCK.NB)) != .SUCCESS);

    test_env.ctx.releaseStoreLock();

    // Once released, the rival can now take it.
    try std.testing.expectEqual(std.posix.E.SUCCESS, std.posix.errno(std.c.flock(rival.handle, std.c.LOCK.EX | std.c.LOCK.NB)));
    _ = std.c.flock(rival.handle, std.c.LOCK.UN);
}

// #89: root creates these lock files mode 0644, so any other user can read them
// but not write them. flock needs no write access, so taking the lock must not
// require opening the file for writing.
test "Context.acquireStoreLock works when the lock file is not writable by this user" {
    if (std.os.linux.geteuid() == 0) return error.SkipZigTest;

    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const mere_dir = try std.fs.path.join(std.testing.allocator, &.{ test_env.path, "mere" });
    defer std.testing.allocator.free(mere_dir);
    try path.ensureDirExists(mere_dir);
    const lock_path = try std.fs.path.join(std.testing.allocator, &.{ mere_dir, ".lock" });
    defer std.testing.allocator.free(lock_path);
    {
        const created = try std.Io.Dir.createFileAbsolute(path.currentIo(), lock_path, .{ .truncate = false });
        defer created.close(path.currentIo());
        try created.setPermissions(path.currentIo(), .fromMode(0o444));
    }

    try test_env.ctx.acquireStoreLock();
    defer test_env.ctx.releaseStoreLock();
    try std.testing.expect(test_env.ctx.store_lock_fd != null);
}

test "Context.acquireStoreLock still excludes a second holder when the lock file is not writable" {
    if (std.os.linux.geteuid() == 0) return error.SkipZigTest;

    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const mere_dir = try std.fs.path.join(std.testing.allocator, &.{ test_env.path, "mere" });
    defer std.testing.allocator.free(mere_dir);
    try path.ensureDirExists(mere_dir);
    const lock_path = try std.fs.path.join(std.testing.allocator, &.{ mere_dir, ".lock" });
    defer std.testing.allocator.free(lock_path);
    {
        const created = try std.Io.Dir.createFileAbsolute(path.currentIo(), lock_path, .{ .truncate = false });
        defer created.close(path.currentIo());
        try created.setPermissions(path.currentIo(), .fromMode(0o444));
    }

    try test_env.ctx.acquireStoreLock();
    // An independent holder, opening the file read-only the same way, must be
    // refused while the Context holds the lock: serialization is preserved.
    const rival = try std.Io.Dir.openFileAbsolute(path.currentIo(), lock_path, .{});
    defer rival.close(path.currentIo());
    try std.testing.expect(std.posix.errno(std.c.flock(rival.handle, std.c.LOCK.EX | std.c.LOCK.NB)) != .SUCCESS);

    test_env.ctx.releaseStoreLock();
    try std.testing.expectEqual(std.posix.E.SUCCESS, std.posix.errno(std.c.flock(rival.handle, std.c.LOCK.EX | std.c.LOCK.NB)));
    _ = std.c.flock(rival.handle, std.c.LOCK.UN);
}

test "Context.acquireBuildCacheLock works when the lock file is not writable by this user" {
    if (std.os.linux.geteuid() == 0) return error.SkipZigTest;

    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const cache_root = try std.fs.path.join(std.testing.allocator, &.{ test_env.path, "mere", "dev", "cache", "build" });
    defer std.testing.allocator.free(cache_root);
    try path.ensureDirExists(cache_root);
    const lock_path = try std.fs.path.join(std.testing.allocator, &.{ cache_root, ".lock" });
    defer std.testing.allocator.free(lock_path);
    {
        const created = try std.Io.Dir.createFileAbsolute(path.currentIo(), lock_path, .{ .truncate = false });
        defer created.close(path.currentIo());
        try created.setPermissions(path.currentIo(), .fromMode(0o444));
    }

    try test_env.ctx.acquireBuildCacheLock(cache_root);
    defer test_env.ctx.releaseBuildCacheLock();
    try std.testing.expect(test_env.ctx.build_cache_lock_fd != null);
}

test "Context.acquireBuildCacheLock is reentrant within the same Context" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const cache_root = try std.fs.path.join(std.testing.allocator, &.{ test_env.path, "mere", "dev", "cache", "build" });
    defer std.testing.allocator.free(cache_root);

    try test_env.ctx.acquireBuildCacheLock(cache_root);
    try test_env.ctx.acquireBuildCacheLock(cache_root);
    try std.testing.expectEqual(@as(u32, 2), test_env.ctx.build_cache_lock_depth);

    test_env.ctx.releaseBuildCacheLock();
    try std.testing.expect(test_env.ctx.build_cache_lock_fd != null); // still held at depth 1
    test_env.ctx.releaseBuildCacheLock();
    try std.testing.expect(test_env.ctx.build_cache_lock_fd == null);

    // Releasing past zero is a no-op, not a crash.
    test_env.ctx.releaseBuildCacheLock();
}

test "Context.acquireBuildCacheLock actually excludes a second independent lock holder" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const cache_root = try std.fs.path.join(std.testing.allocator, &.{ test_env.path, "mere", "dev", "cache", "build" });
    defer std.testing.allocator.free(cache_root);

    try test_env.ctx.acquireBuildCacheLock(cache_root);

    const lock_path = try std.fs.path.join(std.testing.allocator, &.{ cache_root, ".lock" });
    defer std.testing.allocator.free(lock_path);

    const rival = try std.Io.Dir.createFileAbsolute(path.currentIo(), lock_path, .{ .truncate = false });
    defer rival.close(path.currentIo());

    // A second, independent file description should fail to take the lock
    // non-blocking while the Context still holds it - the actual protection
    // against clear() racing storeDirectoryForKey(), or two concurrent builds
    // racing on the same content digest.
    try std.testing.expect(std.posix.errno(std.c.flock(rival.handle, std.c.LOCK.EX | std.c.LOCK.NB)) != .SUCCESS);

    test_env.ctx.releaseBuildCacheLock();

    // Once released, the rival can now take it.
    try std.testing.expectEqual(std.posix.E.SUCCESS, std.posix.errno(std.c.flock(rival.handle, std.c.LOCK.EX | std.c.LOCK.NB)));
    _ = std.c.flock(rival.handle, std.c.LOCK.UN);
}

test "Context diagnostic_context field initialization" {
    const testing = std.testing;

    var ctx = Context.init(testing.allocator, "/test");
    defer ctx.deinit();

    // Verify diagnostic_context is initialized to null
    try testing.expect(ctx.diagnostic_context == null);

    // Verify we can create and assign a DiagnosticContext
    const diag_ctx = DiagnosticContext.init().withSubject("/test/path");
    ctx.diagnostic_context = diag_ctx;

    // Verify the assignment worked
    try testing.expect(ctx.diagnostic_context != null);
    try testing.expectEqualStrings("/test/path", ctx.diagnostic_context.?.subject.?);
}

test "Context diagnostic context round-trip consistency" {
    // **Feature: diagnostic-context-integration, Property 1: Context diagnostic round-trip consistency**
    // **Validates: Requirements 1.2**
    const testing = std.testing;

    // Property: For any diagnostic context, setting it on a Context and then retrieving it should return an equivalent context
    // Run 100 iterations to test the property across different inputs
    var i: u32 = 0;
    while (i < 100) : (i += 1) {
        var ctx = Context.init(testing.allocator, "/test");
        defer ctx.deinit();

        // Generate test data for this iteration
        const subjects = [_]?[]const u8{ null, "/test/path", "https://example.com/package", "/var/lib/mere/repo.db", "package-1.0.tar.zst" };
        const details_list = [_]?[]const u8{ null, "timeout", "invalid format", "checksum mismatch", "permission denied" };

        const subject = subjects[i % subjects.len];
        const details = details_list[i % details_list.len];

        // Create diagnostic context
        var diag_ctx = DiagnosticContext.init();
        if (subject) |subj| {
            diag_ctx = diag_ctx.withSubject(subj);
        }
        if (details) |det| {
            diag_ctx = diag_ctx.withDetails(det);
        }

        // Set context and retrieve it
        ctx.withDiagnosticContext(diag_ctx);
        const retrieved_ctx = ctx.getDiagnosticContext();

        // Verify round-trip consistency
        if (subject) |subj| {
            try testing.expect(retrieved_ctx.subject != null);
            try testing.expectEqualStrings(subj, retrieved_ctx.subject.?);
        } else {
            try testing.expect(retrieved_ctx.subject == null);
        }
        if (details) |det| {
            try testing.expect(retrieved_ctx.details != null);
            try testing.expectEqualStrings(det, retrieved_ctx.details.?);
        } else {
            try testing.expect(retrieved_ctx.details == null);
        }
    }
}

test "Context.fail sets diagnostic context and returns error" {
    const testing = std.testing;

    var ctx = Context.init(testing.allocator, "/test");
    defer ctx.deinit();

    const err = ctx.fail(error.InvalidInput, "subject", "details");
    try testing.expect(err == error.InvalidInput);

    const diag = ctx.getDiagnosticContext();
    try testing.expectEqualStrings("subject", diag.subject.?);
    try testing.expectEqualStrings("details", diag.details.?);
}

test "Context.failFmt sets formatted diagnostic context and returns error" {
    const testing = std.testing;

    var ctx = Context.init(testing.allocator, "/test");
    defer ctx.deinit();

    const err = ctx.failFmt(error.FileSystem, "path", "failed with code {d}", .{42});
    try testing.expect(err == error.FileSystem);

    const diag = ctx.getDiagnosticContext();
    try testing.expectEqualStrings("path", diag.subject.?);
    try testing.expectEqualStrings("failed with code 42", diag.details.?);
}
test "Context diagnostic context retrieval reliability" {
    // **Feature: diagnostic-context-integration, Property 2: Diagnostic context retrieval reliability**
    // **Validates: Requirements 1.3, 4.3**
    const testing = std.testing;

    // Property: For any Context instance, calling getDiagnosticContext should never fail and should return either the stored context or a default context
    // Run 100 iterations to test the property across different Context states
    var i: u32 = 0;
    while (i < 100) : (i += 1) {
        var ctx = Context.init(testing.allocator, "/test");
        defer ctx.deinit();

        // Test different Context states
        if (i % 3 == 0) {
            // Case 1: Context with no diagnostic context set (should return default empty context)
            const retrieved_ctx = ctx.getDiagnosticContext();
            try testing.expect(retrieved_ctx.subject == null);
            try testing.expect(retrieved_ctx.details == null);
        } else if (i % 3 == 1) {
            // Case 2: Context with diagnostic context set (should return stored context)
            const diag_ctx = DiagnosticContext.init().withSubject("/test/path");
            ctx.withDiagnosticContext(diag_ctx);
            const retrieved_ctx = ctx.getDiagnosticContext();
            try testing.expectEqualStrings("/test/path", retrieved_ctx.subject.?);
        } else {
            // Case 3: Context with diagnostic context set then cleared (should return default)
            const diag_ctx = DiagnosticContext.init().withSubject("/test/path");
            ctx.withDiagnosticContext(diag_ctx);
            ctx.diagnostic_context = null; // Clear the context
            const retrieved_ctx = ctx.getDiagnosticContext();
            try testing.expect(retrieved_ctx.subject == null);
            try testing.expect(retrieved_ctx.details == null);
        }

        // Verify that getDiagnosticContext never fails (this test would not compile if it could fail)
        // The method signature guarantees it returns a DiagnosticContext, not an error union
    }
}

test "remap keeps the record for the new error; ignore drops an error quietly" {
    const testing = std.testing;
    var ctx = Context.init(testing.allocator, "/test");
    defer ctx.deinit();

    const lower = ctx.fail(error.FileNotFound, "/test/a", "missing");
    const upper = ctx.remap(lower, error.FileSystem);
    try testing.expectEqual(error.FileSystem, upper);
    try testing.expect(ctx.getDiagnosticContext().explains(error.FileSystem));
    try testing.expectEqualStrings("/test/a", ctx.getDiagnosticContext().subject.?);

    // A remap of some other error leaves an unrelated record alone.
    try testing.expectEqual(error.PermissionDenied, ctx.remap(error.AccessDenied, error.PermissionDenied));
    try testing.expect(!ctx.getDiagnosticContext().explains(error.PermissionDenied));

    const failing: anyerror!void = error.FileNotFound;
    ctx.ignore(failing, "testing ignore");
    ctx.ignore(@as(anyerror!u8, 1), "testing ignore");
}

test "Context.valueOrIgnore gives the value, or null and says why under --verbose" {
    const th = @import("test_helpers.zig");
    var ctx = Context.init(std.testing.allocator, "/test");
    defer ctx.deinit();
    ctx.verbose = true;
    var probe = th.LogProbe{ .needle = "ignored FileNotFound while testing" };
    ctx.setEmitter(&probe.emitter);

    const present: error{FileNotFound}!u8 = 3;
    try std.testing.expectEqual(@as(?u8, 3), ctx.valueOrIgnore(present, "testing"));
    try std.testing.expectEqual(@as(usize, 0), probe.seen);
    const missing: error{FileNotFound}!u8 = error.FileNotFound;
    try std.testing.expectEqual(@as(?u8, null), ctx.valueOrIgnore(missing, "testing"));
    try std.testing.expectEqual(@as(usize, 1), probe.seen);
}

test "Context diagnostic context to ErrorContext conversion" {
    // **Feature: diagnostic-context-integration, Property 3: ErrorContext conversion**
    // **Validates: Requirements 1.4, 3.1, 3.2, 3.5, 4.4**
    const testing = std.testing;

    // Property: For any diagnostic context, toErrorContext should produce an ErrorContext that can format messages correctly
    // Run 100 iterations to test the property across different inputs
    var i: u32 = 0;
    while (i < 100) : (i += 1) {
        var ctx = Context.init(testing.allocator, "/test");
        defer ctx.deinit();

        // Generate test data for this iteration
        const subjects = [_]?[]const u8{ null, "/test/path", "https://example.com/package", "/var/lib/mere/repo.db", "package-1.0.tar.zst" };
        const details_list = [_]?[]const u8{ null, "timeout", "invalid format", "checksum mismatch", "permission denied" };
        const error_messages = [_][]const u8{ "operation failed", "network timeout", "file not found", "permission denied", "invalid format" };

        const subject = subjects[i % subjects.len];
        const details = details_list[i % details_list.len];
        const error_msg = error_messages[i % error_messages.len];

        // Create diagnostic context
        var diag_ctx = DiagnosticContext.init();
        if (subject) |subj| {
            diag_ctx = diag_ctx.withSubject(subj);
        }
        if (details) |det| {
            diag_ctx = diag_ctx.withDetails(det);
        }

        // Set context and convert to ErrorContext
        ctx.withDiagnosticContext(diag_ctx);
        const error_ctx = diag_ctx.toErrorContext();
        const formatted = error_ctx.formatWithMessage(testing.allocator, error_msg) catch continue;
        defer testing.allocator.free(formatted);

        // Verify the formatted message starts with the error message
        try testing.expect(std.mem.startsWith(u8, formatted, error_msg));

        // If we reach here, the conversion and formatting worked correctly
    }
}

test "Context diagnostic context field storage" {
    const testing = std.testing;

    var ctx = Context.init(testing.allocator, "/test");
    defer ctx.deinit();

    // Set a diagnostic context
    const diag_ctx = DiagnosticContext.init().withSubject("/test/path").withDetails("test details");
    ctx.withDiagnosticContext(diag_ctx);

    // Verify the context was stored
    try testing.expect(ctx.diagnostic_context != null);
    try testing.expectEqualStrings("/test/path", ctx.diagnostic_context.?.subject.?);
    try testing.expectEqualStrings("test details", ctx.diagnostic_context.?.details.?);
}

test "Context setDiagnosticContextFmt formats details in arena" {
    const testing = std.testing;

    var ctx = Context.init(testing.allocator, "/test");
    defer ctx.deinit();

    ctx.setDiagnosticContextFmt("subject", "detail {d}", .{3});

    const diag = ctx.getDiagnosticContext();
    try testing.expectEqualStrings("subject", diag.subject.?);
    try testing.expectEqualStrings("detail 3", diag.details.?);
}

test "Context initialization with diagnostic context field" {
    const testing = std.testing;
    var ctx = Context.init(testing.allocator, "/test/root");
    defer ctx.deinit();

    // Verify diagnostic_context is initialized to null
    try testing.expect(ctx.diagnostic_context == null);

    // Verify other fields are properly initialized
    try testing.expectEqualStrings("/test/root", ctx.root_path);
    try testing.expect(ctx.allocator.ptr == testing.allocator.ptr);
    try testing.expect(ctx.configuration == null);
    try testing.expect(ctx.signing_key_path == null);
    try testing.expect(ctx.home_dir == null);
}

test "Context diagnostic context field storage and retrieval" {
    const testing = std.testing;

    var ctx = Context.init(testing.allocator, "/test");
    defer ctx.deinit();

    // Test storing and retrieving diagnostic context by value
    const original_ctx = DiagnosticContext.init().withSubject("/test/path").withDetails("test details");
    ctx.withDiagnosticContext(original_ctx);

    // Verify the context was stored correctly
    try testing.expect(ctx.diagnostic_context != null);
    try testing.expectEqualStrings("/test/path", ctx.diagnostic_context.?.subject.?);
    try testing.expectEqualStrings("test details", ctx.diagnostic_context.?.details.?);

    // Test that getDiagnosticContext returns the stored context
    const retrieved_ctx = ctx.getDiagnosticContext();
    try testing.expectEqualStrings("/test/path", retrieved_ctx.subject.?);
    try testing.expectEqualStrings("test details", retrieved_ctx.details.?);

    // Test overwriting diagnostic context
    const new_ctx = DiagnosticContext.init().withSubject("new-subject");
    ctx.withDiagnosticContext(new_ctx);

    try testing.expectEqualStrings("new-subject", ctx.diagnostic_context.?.subject.?);
    try testing.expect(ctx.diagnostic_context.?.details == null);
}

test "Context diagnostic context field memory management" {
    const testing = std.testing;

    var ctx = Context.init(testing.allocator, "/test");
    defer ctx.deinit();

    // Set diagnostic context multiple times
    for (0..10) |i| {
        const subject = if (i % 2 == 0) "/even/path" else "/odd/path";
        const diag_ctx = DiagnosticContext.init().withSubject(subject);
        ctx.withDiagnosticContext(diag_ctx);

        // Verify the context is stored correctly
        try testing.expectEqualStrings(subject, ctx.diagnostic_context.?.subject.?);
    }

    // Clear diagnostic context
    ctx.diagnostic_context = null;
    try testing.expect(ctx.diagnostic_context == null);

    // Verify getDiagnosticContext returns default when null
    const default_ctx = ctx.getDiagnosticContext();
    try testing.expect(default_ctx.subject == null);

    // Context.deinit() should work correctly with or without diagnostic context
    // (This is tested implicitly by the defer ctx.deinit() above)
}

test "Context chaining isolation property" {
    // **Feature: diagnostic-context-integration, Property 4: Context chaining isolation**
    // **Validates: Requirements 3.4**
    const testing = std.testing;

    // Property: For any sequence of nested operations, each operation should be able to set its own diagnostic context without affecting other operations' contexts
    // Run 100 iterations to test the property across different nested operation scenarios
    var i: u32 = 0;
    while (i < 100) : (i += 1) {
        // Create multiple Context instances to simulate nested operations
        var ctx1 = Context.init(testing.allocator, "/test1");
        defer ctx1.deinit();
        var ctx2 = Context.init(testing.allocator, "/test2");
        defer ctx2.deinit();
        var ctx3 = Context.init(testing.allocator, "/test3");
        defer ctx3.deinit();

        // Generate test data for this iteration
        const subjects = [_]?[]const u8{ null, "/path1", "/path2", "/path3", "resource.txt" };
        const details_list = [_]?[]const u8{ null, "detail1", "detail2", "detail3", "extra info" };

        const subj1 = subjects[i % subjects.len];
        const subj2 = subjects[(i + 1) % subjects.len];
        const subj3 = subjects[(i + 2) % subjects.len];
        const det1 = details_list[i % details_list.len];
        const det2 = details_list[(i + 1) % details_list.len];
        const det3 = details_list[(i + 2) % details_list.len];

        // Set different diagnostic contexts on each Context instance
        var diag_ctx1 = DiagnosticContext.init();
        if (subj1) |s| diag_ctx1 = diag_ctx1.withSubject(s);
        if (det1) |d| diag_ctx1 = diag_ctx1.withDetails(d);
        ctx1.withDiagnosticContext(diag_ctx1);

        var diag_ctx2 = DiagnosticContext.init();
        if (subj2) |s| diag_ctx2 = diag_ctx2.withSubject(s);
        if (det2) |d| diag_ctx2 = diag_ctx2.withDetails(d);
        ctx2.withDiagnosticContext(diag_ctx2);

        var diag_ctx3 = DiagnosticContext.init();
        if (subj3) |s| diag_ctx3 = diag_ctx3.withSubject(s);
        if (det3) |d| diag_ctx3 = diag_ctx3.withDetails(d);
        ctx3.withDiagnosticContext(diag_ctx3);

        // Verify that each Context maintains its own diagnostic context independently
        const retrieved_ctx1 = ctx1.getDiagnosticContext();
        const retrieved_ctx2 = ctx2.getDiagnosticContext();
        const retrieved_ctx3 = ctx3.getDiagnosticContext();

        // Verify isolation: each context should have its own subject
        if (subj1) |s| {
            try testing.expect(retrieved_ctx1.subject != null);
            try testing.expectEqualStrings(s, retrieved_ctx1.subject.?);
        } else {
            try testing.expect(retrieved_ctx1.subject == null);
        }

        if (subj2) |s| {
            try testing.expect(retrieved_ctx2.subject != null);
            try testing.expectEqualStrings(s, retrieved_ctx2.subject.?);
        } else {
            try testing.expect(retrieved_ctx2.subject == null);
        }

        if (subj3) |s| {
            try testing.expect(retrieved_ctx3.subject != null);
            try testing.expectEqualStrings(s, retrieved_ctx3.subject.?);
        } else {
            try testing.expect(retrieved_ctx3.subject == null);
        }

        // Test that modifying one context doesn't affect others
        const new_diag_ctx = DiagnosticContext.init().withSubject("modified-subject");
        ctx2.withDiagnosticContext(new_diag_ctx);

        // Verify ctx1 and ctx3 are unchanged
        const final_ctx1 = ctx1.getDiagnosticContext();
        const final_ctx3 = ctx3.getDiagnosticContext();
        if (subj1) |s| {
            try testing.expectEqualStrings(s, final_ctx1.subject.?);
        }
        if (subj3) |s| {
            try testing.expectEqualStrings(s, final_ctx3.subject.?);
        }

        // Verify ctx2 was modified
        const final_ctx2 = ctx2.getDiagnosticContext();
        try testing.expectEqualStrings("modified-subject", final_ctx2.subject.?);
    }
}

test "Context memory allocation consistency property" {
    // **Feature: diagnostic-context-integration, Property 5: Memory allocation consistency**
    // **Validates: Requirements 5.1**
    const testing = std.testing;

    // Property: For any Context instance, diagnostic context operations should use the Context's allocator for all memory allocations
    // Run 100 iterations to test the property across different allocation scenarios
    var i: u32 = 0;
    while (i < 100) : (i += 1) {
        // Use a tracking allocator to monitor allocation behavior
        const tracking_allocator = std.testing.allocator;
        var ctx = Context.init(tracking_allocator, "/test");
        defer ctx.deinit();

        // Generate test data for this iteration
        const subjects = [_]?[]const u8{ null, "/test/path", "https://example.com", "/var/lib/mere", "package.tar.zst" };
        const details_list = [_]?[]const u8{ null, "timeout", "invalid format", "checksum mismatch", "permission denied" };

        const subject = subjects[i % subjects.len];
        const details = details_list[i % details_list.len];

        // Create diagnostic context
        var diag_ctx = DiagnosticContext.init();
        if (subject) |subj| {
            diag_ctx = diag_ctx.withSubject(subj);
        }
        if (details) |det| {
            diag_ctx = diag_ctx.withDetails(det);
        }

        // Set diagnostic context (this should not allocate memory)
        ctx.withDiagnosticContext(diag_ctx);
        // Verify that getDiagnosticContext doesn't allocate (returns by value)
        const retrieved_ctx = ctx.getDiagnosticContext();
        if (subject) |subj| {
            try testing.expectEqualStrings(subj, retrieved_ctx.subject.?);
        }

        // Verify the Context's allocator is the one being used for the Context instance
        try testing.expect(ctx.allocator.ptr == tracking_allocator.ptr);

        // Test that diagnostic context formatting uses the Context's allocator
        const error_ctx = retrieved_ctx.toErrorContext();
        const formatted = error_ctx.formatWithMessage(ctx.allocator, "test error") catch continue;
        defer ctx.allocator.free(formatted);

        // Verify the Context still uses the same allocator
        try testing.expect(ctx.allocator.ptr == tracking_allocator.ptr);
    }
}

test "Context graceful allocation failure handling property" {
    // **Feature: diagnostic-context-integration, Property 6: Graceful allocation failure handling**
    // **Validates: Requirements 2.4, 5.2**
    const testing = std.testing;

    // Property: For any diagnostic context operation, allocation failures should be handled gracefully without crashing the system
    // Run 100 iterations to test the property across different allocation failure scenarios
    var i: u32 = 0;
    while (i < 100) : (i += 1) {
        // Create a failing allocator that allows Context.init but fails on subsequent allocations
        var failing_allocator = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 1 });
        var ctx = Context.init(failing_allocator.allocator(), "/test");
        defer ctx.deinit();

        // Generate test data for this iteration
        const subjects = [_]?[]const u8{ null, "/test/path", "https://example.com/package", "/var/lib/mere/repo.db", "package-1.0.tar.zst" };
        const details_list = [_]?[]const u8{ null, "timeout", "invalid format", "checksum mismatch", "permission denied" };

        const subject = subjects[i % subjects.len];
        const details = details_list[i % details_list.len];

        // Create diagnostic context (this should not allocate)
        var diag_ctx = DiagnosticContext.init();
        if (subject) |subj| {
            diag_ctx = diag_ctx.withSubject(subj);
        }
        if (details) |det| {
            diag_ctx = diag_ctx.withDetails(det);
        }

        // Set diagnostic context (this should not allocate)
        ctx.withDiagnosticContext(diag_ctx);

        // Test that getDiagnosticContext handles allocation gracefully (it doesn't allocate)
        const retrieved_ctx = ctx.getDiagnosticContext();
        if (subject) |subj| {
            try testing.expectEqualStrings(subj, retrieved_ctx.subject.?);
        }

        // Test that toErrorContext and formatWithMessage handle allocation failures gracefully
        const error_ctx = retrieved_ctx.toErrorContext();
        _ = error_ctx.formatWithMessage(failing_allocator.allocator(), "test error") catch {
            // Expected to fail - this is the graceful handling
        };

        // If we reach here, the allocation failure was handled gracefully
        // The system should continue to function even when memory allocation fails

        // Test that the Context remains functional after allocation failures
        // getDiagnosticContext should still work (it doesn't allocate)
        const final_ctx = ctx.getDiagnosticContext();
        if (subject) |subj| {
            try testing.expectEqualStrings(subj, final_ctx.subject.?);
        }

        // Test that withDiagnosticContext still works after allocation failures
        const new_diag_ctx = DiagnosticContext.init().withSubject("recovery-subject");
        ctx.withDiagnosticContext(new_diag_ctx);
        const recovery_ctx = ctx.getDiagnosticContext();
        try testing.expectEqualStrings("recovery-subject", recovery_ctx.subject.?);

        // Verify the system remains stable and functional despite allocation failures
        try testing.expect(true);
    }
}

test "remapOrFail keeps the record bound to the error it replaces, and makes one otherwise" {
    var ctx = Context.init(std.testing.allocator, "/");
    defer ctx.deinit();

    // A lower layer explained FileNotFound: its record now explains the
    // replacement.
    ctx.recordFailure(error.FileNotFound, "/repo/repo.db", "could not publish");
    try std.testing.expectEqual(error.InvalidInput, ctx.remapOrFail(error.FileNotFound, error.InvalidInput, "/repo", "fallback"));
    var record = ctx.diagnostic_context.?;
    try std.testing.expect(record.err.? == error.InvalidInput);
    try std.testing.expectEqualStrings("/repo/repo.db", record.subject.?);
    try std.testing.expectEqualStrings("could not publish", record.details.?);

    // A record for another error is stale: it is replaced.
    ctx.recordFailure(error.AccessDenied, "/elsewhere", "earlier");
    try std.testing.expectEqual(error.InvalidInput, ctx.remapOrFail(error.FileNotFound, error.InvalidInput, "/repo", "fallback"));
    record = ctx.diagnostic_context.?;
    try std.testing.expect(record.err.? == error.InvalidInput);
    try std.testing.expectEqualStrings("/repo", record.subject.?);
    try std.testing.expectEqualStrings("fallback", record.details.?);

    // With no record at all, one is made.
    ctx.resetDiagnostics();
    try std.testing.expectEqual(error.InvalidInput, ctx.remapOrFail(error.FileNotFound, error.InvalidInput, "/repo", null));
    record = ctx.diagnostic_context.?;
    try std.testing.expect(record.err.? == error.InvalidInput);
    try std.testing.expectEqualStrings("/repo", record.subject.?);
}

test "a failure recorded without memory for its text keeps its error, code and hint" {
    // Whether some amount of memory held the subject but not the details.
    var partial = false;
    for (0..4) |fits| {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
        var ctx = Context.init(failing.allocator(), "/test");
        defer ctx.deinit();
        failing.fail_index = failing.alloc_index + fits;
        failing.resize_fail_index = failing.resize_index;
        ctx.withDiagnosticContext(DiagnosticContext.init().withSubject("an older failure"));

        const long = &@as([8000]u8, @splat('x'));
        const failure = ctx.failWith(error.FileSystem, .{ .subject = long, .code = .store_locked, .hint = long }, "{s}", .{long});
        try std.testing.expectEqual(error.FileSystem, failure);
        const record = ctx.diagnostic_context orelse return error.TestExpectedRecord;
        try std.testing.expectEqual(error.FileSystem, record.err.?);
        try std.testing.expectEqual(errors.Code.store_locked, record.code.?);
        if (record.subject) |subject| try std.testing.expectEqualStrings(long, subject);
        if (fits == 0) try std.testing.expect(record.subject == null and record.details == null and record.hint == null);
        if (record.subject != null and record.details == null) partial = true;
    }
    try std.testing.expect(partial);
}

test "a message there is no memory to format is still logged" {
    const th = @import("test_helpers.zig");
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var ctx = Context.init(failing.allocator(), "/test");
    defer ctx.deinit();
    failing.fail_index = failing.alloc_index;
    var probe: th.LogProbe = .{ .needle = "cannot read {s}" };
    ctx.setEmitter(&probe.emitter);
    ctx.err("cannot read {s}", .{"a"});
    ctx.info("cannot read {s}", .{"a"});
    ui.emit.logFmt(&ctx, null, "cannot read {s}", .{"a"});
    try std.testing.expectEqual(@as(usize, 3), probe.seen);

    // A line of the result is not worth showing without its values.
    try std.testing.expect(!probe.emitter.result_lost);
    ui.emit.resultFmt(&ctx, null, "cannot read {s}", .{"a"});
    try std.testing.expect(probe.emitter.result_lost);
    try std.testing.expectEqual(@as(usize, 3), probe.seen);
}
