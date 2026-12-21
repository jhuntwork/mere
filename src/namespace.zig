const std = @import("std");
const repeat = @import("repeat.zig").repeat;
const errors = @import("errors.zig");
const path_mod = @import("path.zig");
const scratch = @import("scratch.zig");
const Context = @import("mere.zig").Context;
const posix = std.posix;

const linux = std.os.linux;
const MS = linux.MS;

const DEV_NULL_MAJOR: u32 = 1;
const DEV_NULL_MINOR: u32 = 3;
const DEV_ZERO_MAJOR: u32 = 1;
const DEV_ZERO_MINOR: u32 = 5;
const DEV_RANDOM_MAJOR: u32 = 1;
const DEV_RANDOM_MINOR: u32 = 8;
const DEV_URANDOM_MAJOR: u32 = 1;
const DEV_URANDOM_MINOR: u32 = 9;
const DEV_TTY_MAJOR: u32 = 5;
const DEV_TTY_MINOR: u32 = 0;

// Where session trees live. Both forms are a single directory under a parent we
// did not create, so exactly one directory needs the ownership and mode checks
// in `ensurePrivateBaseDir`.
//
// The fallback is uid-scoped rather than a shared "/tmp/mere": a shared name in
// a world-writable directory belongs to whichever user runs mere first, which
// both locks every other user out and lets that user (or anyone who wins the
// race to create it) choose where another user's session tree - including the
// overlayfs upperdir backing /etc inside `mere shell` - is stored.
fn buildEnvBasePath(allocator: std.mem.Allocator, xdg_runtime: ?[]const u8) ![]const u8 {
    if (xdg_runtime) |runtime| {
        return std.fs.path.join(allocator, &.{ runtime, "mere-env" });
    }
    return allocator.print("/tmp/mere-env-{d}", .{linux.geteuid()});
}

// Create the session base directory owned by us and reachable only by us, or
// refuse to use it. Anything already at that path that is a symlink, is owned
// by someone else, or grants group/other access is treated as hostile rather
// than reused.
fn ensurePrivateBaseDir(base: []const u8) EnvError!void {
    const base_c = toCString(base) catch return EnvError.OutOfMemory;
    defer std.heap.page_allocator.free(base_c);

    switch (linux.errno(linux.mkdir(base_c.ptr, 0o700))) {
        .SUCCESS, .EXIST => {},
        else => return EnvError.SessionSetupError,
    }

    // AT_SYMLINK_NOFOLLOW: a symlink planted at this path must be rejected,
    // not followed. (Zig does not expose stat/lstat on Linux; statx is the
    // supported route.)
    var stx: std.os.linux.Statx = undefined;
    const want: std.os.linux.STATX = .{ .TYPE = true, .MODE = true, .UID = true };
    const rc = std.os.linux.statx(
        std.posix.AT.FDCWD,
        base_c.ptr,
        @bitCast(@as(u32, std.posix.AT.SYMLINK_NOFOLLOW)),
        want,
        &stx,
    );
    if (std.posix.errno(rc) != .SUCCESS) return EnvError.SessionSetupError;
    // Support varies by filesystem, so confirm the kernel actually filled the
    // fields we are about to make a trust decision on.
    if (!stx.mask.TYPE or !stx.mask.MODE or !stx.mask.UID) return EnvError.SessionSetupError;

    if (stx.mode & std.os.linux.S.IFMT != std.os.linux.S.IFDIR) return EnvError.SessionSetupError;
    if (stx.uid != linux.geteuid()) return EnvError.SessionSetupError;
    if (stx.mode & 0o077 != 0) return EnvError.SessionSetupError;
}

pub const EnvMode = enum {
    shell,
    build,
};

pub const EnvOptions = struct {
    profile_root: []const u8,
    command: ?[]const []const u8 = null,
    cwd: ?[]const u8 = null,
    workspace: ?[]const u8 = null,
    // Build namespaces run as real user by default; set true for recipes that require root-inside-namespace.
    needs_root: bool = false,
    no_etc_overlay: bool = false,
    env: ?[]const [*:0]const u8 = null,
    output_handler: ?OutputHandler = null,
    // The host path to the mere directory (contains store/, keys/, config.kdl).
    // Bind-mounted into the namespace so store symlinks resolve.
    // Defaults to "/mere"; set to "{root}/mere" when using --root.
    mere_root: []const u8 = "/mere",
    // Run the command in its own network namespace, which has only a loopback
    // interface. Outbound connections fail with ENETUNREACH. Build mode only.
    no_network: bool = false,
};

pub const OutputHandler = struct {
    ctx: *anyopaque,
    handleFn: *const fn (ctx: *anyopaque, bytes: []const u8, is_stderr: bool) void,

    pub fn handle(self: OutputHandler, bytes: []const u8, is_stderr: bool) void {
        self.handleFn(self.ctx, bytes, is_stderr);
    }
};

pub fn cloneHostEnvWithVar(
    allocator: std.mem.Allocator,
    key: []const u8,
    value: []const u8,
) ![]const [*:0]const u8 {
    var env_map = std.process.Environ.Map.init(allocator);
    defer env_map.deinit();

    const envp = std.c.environ;
    var i: usize = 0;
    while (envp[i]) |entry| : (i += 1) {
        const kv = std.mem.span(entry);
        const sep = std.mem.indexOfScalar(u8, kv, '=') orelse continue;
        try env_map.put(kv[0..sep], kv[sep + 1 ..]);
    }

    try env_map.put(key, value);

    const count = env_map.count();
    var result = try allocator.alloc([*:0]const u8, count);
    errdefer allocator.free(result);

    var result_index: usize = 0;
    errdefer {
        var j: usize = 0;
        while (j < result_index) : (j += 1) {
            const slice = std.mem.span(result[j]);
            allocator.free(result[j][0 .. slice.len + 1]);
        }
    }

    var it = env_map.iterator();
    while (it.next()) |entry| {
        const kv = try allocator.print("{s}={s}", .{ entry.key_ptr.*, entry.value_ptr.* });
        defer allocator.free(kv);
        const kv_z = try allocator.dupeSentinel(u8, kv, 0);
        result[result_index] = kv_z.ptr;
        result_index += 1;
    }

    return result;
}

pub fn freeOwnedEnv(allocator: std.mem.Allocator, envp: []const [*:0]const u8) void {
    for (envp) |ptr| {
        const slice = std.mem.span(ptr);
        allocator.free(ptr[0 .. slice.len + 1]);
    }
    allocator.free(envp);
}

const SessionInfo = struct {
    id: [32]u8,
    base_path: []const u8,
    root_path: []const u8,
    mode: EnvMode,
    allocator: std.mem.Allocator,
    /// Liveness claim on the session tree (spec §4.3). On the success path we
    /// never get here: execve replaces us and the inherited lock is released by
    /// the kernel when the command exits. On an error path, dropping the claim
    /// is what makes the half-built tree reclaimable by the next sweep.
    claim: scratch.Claim,

    pub fn deinit(self: *SessionInfo) void {
        self.claim.release();
        self.allocator.free(self.base_path);
        self.allocator.free(self.root_path);
    }
};

const NamespaceIdentity = struct {
    uid: linux.uid_t,
    gid: linux.gid_t,
};

fn insideIdentity(mode: EnvMode, needs_root: bool, original_uid: linux.uid_t, original_gid: linux.gid_t) NamespaceIdentity {
    return if (mode == .build and needs_root)
        .{ .uid = 0, .gid = 0 }
    else
        .{ .uid = original_uid, .gid = original_gid };
}

const Std = errors.StandardErrors;
pub const EnvError = Std.OutOfMemory || Std.FileSystem || Std.PermissionDenied || Std.InvalidInput || error{
    UserNamespacesDisabled,
    OverlayFsUnavailable,
    ProfileNotFound,
    WorkspaceNotFound,
    SessionSetupError,
    SyntheticRootSetupError,
    DeviceSetupError,
    EtcSetupError,
    WorkingDirectoryUnavailable,
    UnshareError,
    MountPrivateError, // mount(MS_PRIVATE) failed
    MountRestricted, // mount syscall was denied by kernel/sandbox policy
    MountSourceMissing, // bind mount source path does not exist
    MountBindError, // bind mount failed
    MountTmpfsError, // tmpfs mount failed
    MountProcError, // proc mount failed
    MountOverlayError, // overlayfs mount failed
    ChrootError,
    SetuidError,
    ExecError,
    UidMapError,
    GidMapError,
    NetworkSetupError, // loopback setup failed inside the isolated network namespace
    ForkError,
    MknodError,
};

pub fn enterEnv(ctx: *Context, mode: EnvMode, opts: EnvOptions) EnvError!void {
    const allocator = ctx.allocator;
    try validateInputs(opts, mode);
    try checkCapabilities(mode, opts.no_etc_overlay);

    const original_uid = linux.getuid();
    const original_gid = linux.getgid();
    const identity = insideIdentity(mode, opts.needs_root, original_uid, original_gid);

    try createUserNamespace(ctx);
    try writeIdMappings(ctx, original_uid, original_gid, identity);
    if (opts.no_network) {
        try createNetworkNamespace(ctx);
        try bringUpLoopback(ctx);
    }
    try createMountNamespace(ctx);
    try createPidNamespace(ctx);
    try makeMountsPrivate();

    // A private procfs can only be mounted by a process that is itself inside
    // the new PID namespace, and unshare(CLONE_NEWPID) moves only *children*
    // into it - so everything from here runs in a forked child that is PID 1
    // there.
    //
    // The alternative, bind-mounting the host /proc, leaks the entire host
    // process table into the environment: measured on a developer machine, 246
    // host pids visible and 91 host command lines readable from inside a
    // `mere shell`. It is not a full chroot escape - the user namespace's
    // ptrace gate already blocks /proc/<pid>/root and /proc/<pid>/environ for
    // processes outside it - but a build or shell has no business enumerating
    // what else is running on the machine, and a procfs that reflects this PID
    // namespace is what "isolated build" is supposed to mean.
    const child_pid = try forkPidNamespaceInit();
    if (child_pid != 0) {
        // Not in the new PID namespace; the child is its init. Reap it and
        // mirror its status so callers still observe the command's result.
        std.process.exit(waitForExitStatus(child_pid));
    }

    var session = try createSession(allocator, mode);
    defer session.deinit();

    try buildSyntheticRoot(allocator, &session, opts.profile_root, opts.mere_root);

    switch (mode) {
        .shell => try applyShellMounts(allocator, &session, opts),
        .build => try applyBuildMounts(allocator, &session, opts),
    }

    try mountProc(allocator, session.root_path);
    try mountTmpfsInRoot(allocator, session.root_path, "tmp");
    try chrootAndChdir(session.root_path, opts.cwd);
    try dropPrivileges(identity.uid, identity.gid);
    try execCommand(allocator, opts.command, opts.env);
}

/// Largest setup-failure report the forked child sends to the parent. The
/// error name always fits; the subject and details are cut to the space left.
const setup_report_max = 2048;

/// Lay out a setup failure as `name NUL subject NUL details`. The name comes
/// first so a report with no subject or details is just the name.
fn encodeSetupFailure(buf: *[setup_report_max]u8, name: []const u8, subject: ?[]const u8, details: ?[]const u8) []const u8 {
    var len: usize = 0;
    const name_len = @min(name.len, buf.len);
    @memcpy(buf[0..name_len], name[0..name_len]);
    len = name_len;
    if (subject == null and details == null) return buf[0..len];

    for ([_]?[]const u8{ subject, details }) |field| {
        if (len >= buf.len) break;
        buf[len] = 0;
        len += 1;
        const text = field orelse "";
        const room = buf.len - len;
        const n = @min(text.len, room);
        @memcpy(buf[len..][0..n], text[0..n]);
        len += n;
    }
    return buf[0..len];
}

const SetupFailure = struct {
    name: []const u8,
    subject: ?[]const u8,
    details: ?[]const u8,
};

fn decodeSetupFailure(bytes: []const u8) SetupFailure {
    var it = std.mem.splitScalar(u8, bytes, 0);
    const name = it.next() orelse "";
    const subject = it.next();
    const details = it.next();
    return .{
        .name = name,
        .subject = if (subject) |v| (if (v.len > 0) v else null) else null,
        .details = if (details) |v| (if (v.len > 0) v else null) else null,
    };
}

/// Whether namespace setup reported diagnostic details of its own, given the
/// details the context held before it ran. Callers use this to keep those
/// details instead of replacing them with a generic message.
pub fn reportedDetails(ctx: *Context, before: ?[]const u8) bool {
    const now = ctx.getDiagnosticContext().details orelse return false;
    const prior = before orelse return true;
    return now.ptr != prior.ptr or now.len != prior.len;
}

pub fn forkAndEnterEnv(ctx: *Context, mode: EnvMode, opts: EnvOptions) EnvError!u8 {
    return forkAndEnterEnvWith(ctx, mode, opts, enterEnv);
}

fn forkAndEnterEnvWith(ctx: *Context, mode: EnvMode, opts: EnvOptions, enter_fn: *const fn (*Context, EnvMode, EnvOptions) EnvError!void) EnvError!u8 {
    var stdout_pipe: [2]posix.fd_t = undefined;
    if (linux.errno(linux.pipe(&stdout_pipe)) != .SUCCESS) return EnvError.ForkError;
    var child_started = false;
    errdefer if (!child_started) {
        _ = linux.close(stdout_pipe[0]);
        _ = linux.close(stdout_pipe[1]);
    };
    var stderr_pipe: [2]posix.fd_t = undefined;
    if (linux.errno(linux.pipe(&stderr_pipe)) != .SUCCESS) return EnvError.ForkError;
    errdefer if (!child_started) {
        _ = linux.close(stderr_pipe[0]);
        _ = linux.close(stderr_pipe[1]);
    };

    // Separate setup errors from command output and exit status. Close on exec
    // ensures an executed command cannot keep or write this control channel.
    var setup_pipe: [2]posix.fd_t = undefined;
    if (linux.errno(linux.pipe2(&setup_pipe, .{ .CLOEXEC = true })) != .SUCCESS) return EnvError.ForkError;
    defer {
        _ = linux.close(setup_pipe[0]);
        if (setup_pipe[1] >= 0) _ = linux.close(setup_pipe[1]);
    }

    // libc's fork, not the raw syscall: musl takes its internal locks around
    // the fork and resets its thread state in the child, which then allocates
    // before it execs.
    const pid = std.c.fork();
    if (pid < 0) return EnvError.ForkError;

    if (pid == 0) {
        _ = linux.close(setup_pipe[0]);
        _ = linux.close(stdout_pipe[0]);
        _ = linux.close(stderr_pipe[0]);
        _ = linux.dup2(stdout_pipe[1], linux.STDOUT_FILENO);
        _ = linux.dup2(stderr_pipe[1], linux.STDERR_FILENO);
        _ = linux.close(stdout_pipe[1]);
        _ = linux.close(stderr_pipe[1]);

        // The child inherited the parent's diagnostics. Clear them so only what
        // setup itself reports is sent back, not stale context from before the fork.
        ctx.resetDiagnostics();
        enter_fn(ctx, mode, opts) catch |err| {
            const diag = ctx.getDiagnosticContext();
            var report_buf: [setup_report_max]u8 = undefined;
            const report = encodeSetupFailure(&report_buf, @errorName(err), diag.subject, diag.details);
            var offset: usize = 0;
            while (offset < report.len) {
                const n = linux.write(setup_pipe[1], report.ptr + offset, report.len - offset);
                switch (linux.errno(n)) {
                    .SUCCESS => {},
                    .INTR => continue,
                    else => break,
                }
                if (n == 0) break;
                offset += n;
            }
            std.process.exit(1);
        };
        unreachable;
    }

    child_started = true;
    _ = linux.close(setup_pipe[1]);
    setup_pipe[1] = -1;
    _ = linux.close(stdout_pipe[1]);
    _ = linux.close(stderr_pipe[1]);

    const poll_events = linux.POLL.IN | linux.POLL.HUP | linux.POLL.ERR;
    var poll_fds = [_]linux.pollfd{
        .{ .fd = stdout_pipe[0], .events = poll_events, .revents = 0 },
        .{ .fd = stderr_pipe[0], .events = poll_events, .revents = 0 },
    };
    var open_streams: usize = 2;
    var read_buf: [4096]u8 = undefined;

    while (open_streams > 0) {
        const poll_rc = linux.poll(&poll_fds, poll_fds.len, -1);
        switch (linux.errno(poll_rc)) {
            .SUCCESS => {},
            // EINTR is a legitimate retry; anything else would spin this loop
            // at full CPU forever, so give up on streaming and go collect the
            // child's status instead.
            .INTR => continue,
            else => break,
        }
        if (poll_rc == 0) continue;

        var i: usize = 0;
        while (i < poll_fds.len) : (i += 1) {
            const pfd = &poll_fds[i];
            if (pfd.fd < 0) continue;
            if ((pfd.revents & poll_events) == 0) continue;

            const n = linux.read(pfd.fd, &read_buf, read_buf.len);
            const read_errno = linux.errno(n);
            // A signal-interrupted read is not end-of-stream; closing here
            // would silently truncate the child's output.
            if (read_errno == .INTR) continue;
            if (read_errno == .SUCCESS and n > 0) {
                const data = read_buf[0..n];
                const is_stderr = i == 1;
                if (opts.output_handler) |handler| {
                    handler.handle(data, is_stderr);
                } else {
                    const stream = if (is_stderr) std.Io.File.stderr() else std.Io.File.stdout();
                    ctx.ignore(stream.writeStreamingAll(path_mod.currentIo(), data), "passing the command's output through to the terminal");
                }
            } else {
                _ = linux.close(pfd.fd);
                pfd.fd = -1;
                open_streams -= 1;
            }
        }
    }

    // Any fds still open at this point (the poll loop bailed out) must be
    // released before waiting, or the child could block writing into a pipe
    // nobody is draining.
    for (&poll_fds) |*pfd| {
        if (pfd.fd >= 0) {
            _ = linux.close(pfd.fd);
            pfd.fd = -1;
        }
    }

    // The output descriptors have already been closed above. The remaining
    // failure path must not run their pre-fork cleanup a second time.
    const status = waitForExitStatus(pid);
    var error_buf: [setup_report_max]u8 = undefined;
    var error_len: usize = 0;
    while (error_len < error_buf.len) {
        const n = linux.read(setup_pipe[0], error_buf[error_len..].ptr, error_buf.len - error_len);
        switch (linux.errno(n)) {
            .SUCCESS => {},
            .INTR => continue,
            else => return EnvError.FileSystem,
        }
        if (n == 0) break;
        error_len += n;
    }
    if (error_len != 0) {
        const failure = decodeSetupFailure(error_buf[0..error_len]);
        inline for (@typeInfo(EnvError).error_set.error_names.?) |error_name| {
            if (std.mem.eql(u8, failure.name, error_name)) {
                // The child's context did not survive the fork; restore what it reported.
                if (failure.subject != null or failure.details != null) {
                    ctx.setDiagnosticContext(failure.subject orelse "namespace", failure.details);
                }
                return @field(EnvError, error_name);
            }
        }
        return EnvError.FileSystem;
    }
    return status;
}

fn validateInputs(opts: EnvOptions, mode: EnvMode) EnvError!void {
    std.Io.Dir.accessAbsolute(path_mod.currentIo(), opts.profile_root, .{}) catch |err| {
        return switch (err) {
            error.FileNotFound => EnvError.ProfileNotFound,
            error.AccessDenied => EnvError.PermissionDenied,
            else => EnvError.FileSystem,
        };
    };

    if (opts.cwd) |cwd| {
        if (cwd.len == 0 or cwd[0] != '/') {
            return EnvError.InvalidInput;
        }
    }

    // A shell is interactive and `mere install` needs the network from inside it.
    if (mode == .shell and opts.no_network) return EnvError.InvalidInput;

    if (mode == .build) {
        if (opts.workspace) |ws| {
            std.Io.Dir.accessAbsolute(path_mod.currentIo(), ws, .{}) catch |err| {
                return switch (err) {
                    error.FileNotFound => EnvError.WorkspaceNotFound,
                    error.AccessDenied => EnvError.PermissionDenied,
                    else => EnvError.FileSystem,
                };
            };
        }
    }
}

fn checkCapabilities(mode: EnvMode, no_etc_overlay: bool) EnvError!void {
    const found = probeCapabilities();
    if (found.user_namespaces == false) return EnvError.UserNamespacesDisabled;
    if (mode == .shell and !no_etc_overlay and found.overlayfs == false) return EnvError.OverlayFsUnavailable;
}

/// What the kernel says about what `mere shell` and builds need. Null where
/// it could not be read, which is not treated as missing: the namespace
/// setup itself reports what really fails.
pub const Capabilities = struct {
    /// False when `max_user_namespaces` is 0.
    user_namespaces: ?bool,
    /// False when /proc/filesystems does not list overlay.
    overlayfs: ?bool,
};

pub fn probeCapabilities() Capabilities {
    const io = path_mod.currentIo();
    var found: Capabilities = .{ .user_namespaces = null, .overlayfs = null };
    if (std.Io.Dir.openFileAbsolute(io, "/proc/sys/user/max_user_namespaces", .{})) |file| {
        defer file.close(io);
        var buf: [32]u8 = undefined;
        if (file.readPositionalAll(io, &buf, 0)) |bytes_read| {
            const content = std.mem.trim(u8, buf[0..bytes_read], " \n\t");
            found.user_namespaces = !std.mem.eql(u8, content, "0");
        } else |_| {}
    } else |_| {}

    if (std.Io.Dir.openFileAbsolute(io, "/proc/filesystems", .{})) |file| {
        defer file.close(io);
        var buf: [4096]u8 = undefined;
        if (file.readPositionalAll(io, &buf, 0)) |bytes_read| {
            found.overlayfs = std.mem.indexOf(u8, buf[0..bytes_read], "overlay") != null;
        } else |_| {}
    } else |_| {}
    return found;
}

/// Hint appended when the kernel refuses a namespace operation for permission
/// reasons, so the failure is not mistaken for a damaged profile or package.
const namespace_denied_hint = "; the environment (sandbox, container or kernel policy) is restricting user namespaces. Profiles and packages are not affected";

fn failNamespaceSetup(ctx: *Context, err: EnvError, subject: []const u8, operation: []const u8, cause: []const u8, denied: bool) EnvError {
    if (denied) return ctx.failFmt(err, subject, "{s} failed: {s}{s}", .{ operation, cause, namespace_denied_hint });
    return ctx.failFmt(err, subject, "{s} failed: {s}", .{ operation, cause });
}

/// Whether an unshare errno means the environment forbids or caps the
/// namespace: refused outright (EPERM, EACCES) or the namespace limit is zero
/// or exhausted (ENOSPC, as under `max_user_namespaces=0`).
fn unshareRestricted(errno_value: std.posix.E) bool {
    return errno_value == .PERM or errno_value == .ACCES or errno_value == .NOSPC;
}

fn reportUnshareFailure(ctx: *Context, name: []const u8, errno_value: std.posix.E) EnvError {
    return failNamespaceSetup(ctx, EnvError.UnshareError, name, "unshare", std.enums.tagName(std.posix.E, errno_value) orelse "unknown errno", unshareRestricted(errno_value));
}

fn unshareNamespace(ctx: *Context, flags: usize, name: []const u8) EnvError!void {
    const errno_value = linux.errno(linux.unshare(flags));
    if (errno_value == .SUCCESS) return;
    return reportUnshareFailure(ctx, name, errno_value);
}

fn createUserNamespace(ctx: *Context) EnvError!void {
    return unshareNamespace(ctx, linux.CLONE.NEWUSER, "user namespace");
}

fn writeIdMapFile(ctx: *Context, map_path: []const u8, map: []const u8, err_tag: EnvError) EnvError!void {
    const io = path_mod.currentIo();
    var file = std.Io.Dir.openFileAbsolute(io, map_path, .{ .mode = .write_only }) catch |e| {
        return failNamespaceSetup(ctx, err_tag, map_path, "open", @errorName(e), isPermissionError(e));
    };
    defer file.close(io);
    file.writeStreamingAll(io, map) catch |e| {
        return failNamespaceSetup(ctx, err_tag, map_path, "write", @errorName(e), isPermissionError(e));
    };
}

fn isPermissionError(e: anyerror) bool {
    return e == error.AccessDenied or e == error.PermissionDenied;
}

fn writeIdMappings(ctx: *Context, uid: linux.uid_t, gid: linux.gid_t, identity: NamespaceIdentity) EnvError!void {
    const io = path_mod.currentIo();
    // Disable setgroups before writing gid_map
    if (std.Io.Dir.openFileAbsolute(io, "/proc/self/setgroups", .{ .mode = .write_only })) |file| {
        defer file.close(io);
        // If this does not take effect, the gid_map write below fails and is
        // reported.
        ctx.ignore(file.writeStreamingAll(io, "deny"), "denying setgroups before writing gid_map");
    } else |_| {}

    {
        var buf: [64]u8 = undefined;
        const id_map = std.mem.print(&buf, "{d} {d} 1\n", .{ identity.uid, uid }) catch {
            return EnvError.OutOfMemory;
        };
        try writeIdMapFile(ctx, "/proc/self/uid_map", id_map, EnvError.UidMapError);
    }

    {
        var buf: [64]u8 = undefined;
        const id_map = std.mem.print(&buf, "{d} {d} 1\n", .{ identity.gid, gid }) catch {
            return EnvError.OutOfMemory;
        };
        try writeIdMapFile(ctx, "/proc/self/gid_map", id_map, EnvError.GidMapError);
    }
}

/// A new network namespace holds only a loopback interface, and it is down.
/// Nothing outside the namespace is reachable from it.
fn createNetworkNamespace(ctx: *Context) EnvError!void {
    return unshareNamespace(ctx, linux.CLONE.NEWNET, "network namespace");
}

fn reportLoopbackFailure(ctx: *Context, operation: []const u8, errno_value: std.posix.E) EnvError {
    return failNamespaceSetup(ctx, EnvError.NetworkSetupError, "lo", operation, std.enums.tagName(std.posix.E, errno_value) orelse "unknown errno", false);
}

/// Bring `lo` up so a phase can still talk to itself (test suites, build
/// servers). The interface flags are per network namespace.
fn bringUpLoopback(ctx: *Context) EnvError!void {
    const sock_rc = linux.socket(linux.AF.INET, linux.SOCK.DGRAM | linux.SOCK.CLOEXEC, 0);
    const sock_errno = linux.errno(sock_rc);
    if (sock_errno != .SUCCESS) return reportLoopbackFailure(ctx, "socket", sock_errno);
    const sock: linux.fd_t = @intCast(sock_rc);
    defer _ = linux.close(sock);

    var req = std.mem.zeroes(linux.ifreq);
    @memcpy(req.ifrn.name[0..2], "lo");

    const get_errno = linux.errno(linux.ioctl(sock, linux.SIOCGIFFLAGS, @intFromPtr(&req)));
    if (get_errno != .SUCCESS) return reportLoopbackFailure(ctx, "SIOCGIFFLAGS", get_errno);
    req.ifru.flags.UP = true;
    const set_errno = linux.errno(linux.ioctl(sock, linux.SIOCSIFFLAGS, @intFromPtr(&req)));
    if (set_errno != .SUCCESS) return reportLoopbackFailure(ctx, "SIOCSIFFLAGS", set_errno);
}

fn createMountNamespace(ctx: *Context) EnvError!void {
    return unshareNamespace(ctx, linux.CLONE.NEWNS, "mount namespace");
}

fn createPidNamespace(ctx: *Context) EnvError!void {
    return unshareNamespace(ctx, linux.CLONE.NEWPID, "pid namespace");
}

/// Fork so the child becomes PID 1 of the PID namespace created by
/// `createPidNamespace`. Returns 0 in the child and the child's pid in the
/// parent.
fn forkPidNamespaceInit() EnvError!linux.pid_t {
    const pid = std.c.fork();
    if (pid < 0) return EnvError.ForkError;
    return pid;
}

/// Wait for `pid` and translate its wait status into an exit code, retrying
/// across EINTR. Signal deaths are reported as 128.
fn waitForExitStatus(pid: linux.pid_t) u8 {
    var wait_status: i32 = 0;
    while (true) {
        switch (linux.errno(linux.waitpid(pid, &wait_status, 0))) {
            .SUCCESS => break,
            .INTR => continue,
            else => return 128,
        }
    }
    return decodeWaitStatus(wait_status);
}

/// Translate a `waitpid` status into an exit code. The exit code lives in bits
/// 8-15 when the low 7 bits indicate a normal exit; a signal death reports 128.
fn decodeWaitStatus(wait_status: i32) u8 {
    const status: u32 = @bitCast(wait_status);
    if (status & 0x7f == 0) return @truncate(status >> 8);
    return 128;
}

fn makeMountsPrivate() EnvError!void {
    if (linux.errno(linux.mount(null, "/", null, MS.REC | MS.PRIVATE, 0)) != .SUCCESS) {
        return EnvError.MountPrivateError;
    }
}

fn generateSessionId() [32]u8 {
    var bytes: [16]u8 = undefined;
    path_mod.currentIo().random(&bytes);

    var hex: [32]u8 = undefined;
    const hex_chars = "0123456789abcdef";
    for (bytes, 0..) |b, i| {
        hex[i * 2] = hex_chars[b >> 4];
        hex[i * 2 + 1] = hex_chars[b & 0x0f];
    }
    return hex;
}

fn createSessionAtBase(allocator: std.mem.Allocator, mode: EnvMode, env_base: []const u8) EnvError!SessionInfo {
    const io = path_mod.currentIo();

    // Validate the base before deriving anything under it, so a hostile or
    // wrongly-owned base is rejected rather than populated.
    try ensurePrivateBaseDir(env_base);

    // Reclaim sessions whose owner is gone (spec §4.3). Doing it here keeps the
    // base self-limiting without a separate command: every new session pays a
    // bounded sweep instead of the tree growing once per shell or build for the
    // life of the machine. Opportunistic - a failure here must not stop us
    // creating this session.
    const swept = scratch.sweep(allocator, env_base, scratch.DEFAULT_GRACE_SECONDS);
    if (swept.reclaimed > 0) {
        std.log.debug("reclaimed {d} abandoned namespace session(s)", .{swept.reclaimed});
    }

    const id = generateSessionId();

    const base_path = allocator.print("{s}/{s}/", .{ env_base, id }) catch {
        return EnvError.OutOfMemory;
    };
    errdefer allocator.free(base_path);

    const root_path = allocator.print("{s}root/", .{base_path}) catch {
        return EnvError.OutOfMemory;
    };
    errdefer allocator.free(root_path);

    const dirs_to_create = [_][]const u8{ base_path, root_path };

    for (dirs_to_create) |dir| {
        const clean_dir = if (dir.len > 0 and dir[dir.len - 1] == '/')
            dir[0 .. dir.len - 1]
        else
            dir;

        std.Io.Dir.cwd().createDirPath(io, clean_dir) catch {
            return EnvError.SessionSetupError;
        };
    }

    // Claim the session (spec §4.3). Inheritable, because the session stays in
    // use for as long as the shell or build command runs and that command
    // replaces us via execve - the kernel drops the lock when it exits, which
    // is exactly when the tree becomes garbage.
    const session_dir = base_path[0 .. base_path.len - 1]; // drop trailing '/'
    var session_claim = scratch.claim(allocator, session_dir, true) catch {
        return EnvError.SessionSetupError;
    };
    errdefer session_claim.release();

    if (mode == .shell) {
        const etc_upper = allocator.print("{s}etc-upper", .{base_path}) catch {
            return EnvError.OutOfMemory;
        };
        defer allocator.free(etc_upper);

        const etc_work = allocator.print("{s}etc-work", .{base_path}) catch {
            return EnvError.OutOfMemory;
        };
        defer allocator.free(etc_work);

        std.Io.Dir.cwd().createDirPath(io, etc_upper) catch return EnvError.SessionSetupError;
        std.Io.Dir.cwd().createDirPath(io, etc_work) catch return EnvError.SessionSetupError;
    } else {
        const etc_gen = allocator.print("{s}etc-gen", .{base_path}) catch {
            return EnvError.OutOfMemory;
        };
        defer allocator.free(etc_gen);

        std.Io.Dir.cwd().createDirPath(io, etc_gen) catch return EnvError.SessionSetupError;
    }

    return SessionInfo{
        .id = id,
        .base_path = base_path,
        .root_path = root_path,
        .mode = mode,
        .allocator = allocator,
        .claim = session_claim,
    };
}

fn createSession(allocator: std.mem.Allocator, mode: EnvMode) EnvError!SessionInfo {
    if (std.c.getenv("XDG_RUNTIME_DIR")) |xdg_runtime| {
        const xdg_base = buildEnvBasePath(allocator, std.mem.span(xdg_runtime)) catch {
            return EnvError.OutOfMemory;
        };
        defer allocator.free(xdg_base);

        if (createSessionAtBase(allocator, mode, xdg_base)) |session| {
            return session;
        } else |err| switch (err) {
            EnvError.SessionSetupError => {},
            else => return err,
        }
    }

    const tmp_base = buildEnvBasePath(allocator, null) catch {
        return EnvError.OutOfMemory;
    };
    defer allocator.free(tmp_base);

    return createSessionAtBase(allocator, mode, tmp_base);
}

fn buildSyntheticRoot(allocator: std.mem.Allocator, session: *const SessionInfo, profile_root: []const u8, mere_root: []const u8) EnvError!void {
    const io = path_mod.currentIo();
    const root = if (session.root_path.len > 0 and session.root_path[session.root_path.len - 1] == '/')
        session.root_path[0 .. session.root_path.len - 1]
    else
        session.root_path;

    // Create base directories that aren't from the profile
    const base_dirs = [_][]const u8{ "etc", "home", "tmp", "dev", "proc", "run", "var", "mere" };

    for (base_dirs) |dir| {
        const full_path = std.fs.path.join(allocator, &.{ root, dir }) catch {
            return EnvError.OutOfMemory;
        };
        defer allocator.free(full_path);

        std.Io.Dir.cwd().createDirPath(io, full_path) catch return EnvError.SyntheticRootSetupError;
    }

    if (session.mode == .build) {
        const work_path = std.fs.path.join(allocator, &.{ root, "work" }) catch {
            return EnvError.OutOfMemory;
        };
        defer allocator.free(work_path);

        std.Io.Dir.cwd().createDirPath(io, work_path) catch return EnvError.SyntheticRootSetupError;
    }

    // Bind-mount profile directories (bin, sbin, lib, usr) if they exist in the profile
    // The profile is a "root-ish" view - it has bin/, sbin/, lib/, usr/ at its root
    // which correspond to /bin, /sbin, /lib, /usr in the real system
    const profile_dirs = [_][]const u8{ "bin", "sbin", "lib", "usr" };

    for (profile_dirs) |dir| {
        const source_path = std.fs.path.join(allocator, &.{ profile_root, dir }) catch {
            return EnvError.OutOfMemory;
        };
        defer allocator.free(source_path);

        // Check if this directory exists in the profile
        std.Io.Dir.accessAbsolute(io, source_path, .{}) catch {
            // Directory doesn't exist in profile, skip it
            continue;
        };

        const target_path = std.fs.path.join(allocator, &.{ root, dir }) catch {
            return EnvError.OutOfMemory;
        };
        defer allocator.free(target_path);

        // Create the mount point directory
        std.Io.Dir.cwd().createDirPath(io, target_path) catch return EnvError.SyntheticRootSetupError;

        // Bind-mount the profile directory (read-only for safety)
        try mountBind(source_path, target_path, true);
    }

    // Bind-mount the mere directory so store symlinks resolve.
    // Uses the actual mere root (respects --root flag) rather than hardcoded /mere.
    // This is read-write in shell mode so `mere install` etc. work from inside the shell.
    const mere_target = std.fs.path.join(allocator, &.{ root, "mere" }) catch {
        return EnvError.OutOfMemory;
    };
    defer allocator.free(mere_target);

    const read_only_mere = session.mode == .build;
    try mountBind(mere_root, mere_target, read_only_mere);
}

const BindMountOptions = struct {
    read_only: bool = false,
    recursive: bool = true,
    remount_flags: u32 = 0,

    fn bindFlags(self: BindMountOptions) u32 {
        return MS.BIND | (if (self.recursive) MS.REC else @as(u32, 0));
    }

    fn readOnlyFlags(self: BindMountOptions) u32 {
        return self.bindFlags() | MS.REMOUNT | MS.RDONLY | self.remount_flags;
    }
};

const ShellBindMount = struct {
    source: []const u8,
    target: []const u8,
    options: BindMountOptions = .{},
};

const shell_bind_mounts = [_]ShellBindMount{
    .{ .source = "/home", .target = "home" },
    .{ .source = "/var", .target = "var" },
    .{ .source = "/run", .target = "run" },
    .{ .source = "/dev", .target = "dev" },
    // Mesa/libdrm need sysfs to discover the devices exposed through /dev.
    // Do not import child mounts (debugfs, efivarfs, etc.): remounting the
    // top-level bind read-only would not make those child mounts read-only.
    .{ .source = "/sys", .target = "sys", .options = .{
        .read_only = true,
        .recursive = false,
        .remount_flags = MS.NOSUID | MS.NODEV | MS.NOEXEC,
    } },
};

fn applyShellMounts(allocator: std.mem.Allocator, session: *const SessionInfo, opts: EnvOptions) EnvError!void {
    const root = if (session.root_path.len > 0 and session.root_path[session.root_path.len - 1] == '/')
        session.root_path[0 .. session.root_path.len - 1]
    else
        session.root_path;

    for (shell_bind_mounts) |mount_info| {
        const target = std.fs.path.join(allocator, &.{ root, mount_info.target }) catch {
            return EnvError.OutOfMemory;
        };
        defer allocator.free(target);

        // /sys is shell-only; buildSyntheticRoot deliberately does not expose it.
        std.Io.Dir.cwd().createDirPath(path_mod.currentIo(), target) catch return EnvError.SyntheticRootSetupError;
        try mountBindWithOptions(mount_info.source, target, mount_info.options);
    }

    const etc_target = std.fs.path.join(allocator, &.{ root, "etc" }) catch {
        return EnvError.OutOfMemory;
    };
    defer allocator.free(etc_target);

    if (opts.no_etc_overlay) {
        try mountBind("/etc", etc_target, true);
    } else {
        const base = if (session.base_path.len > 0 and session.base_path[session.base_path.len - 1] == '/')
            session.base_path[0 .. session.base_path.len - 1]
        else
            session.base_path;

        const upperdir = std.fs.path.join(allocator, &.{ base, "etc-upper" }) catch {
            return EnvError.OutOfMemory;
        };
        defer allocator.free(upperdir);

        const workdir = std.fs.path.join(allocator, &.{ base, "etc-work" }) catch {
            return EnvError.OutOfMemory;
        };
        defer allocator.free(workdir);

        mountOverlay(etc_target, "/etc", upperdir, workdir) catch {
            try mountBind("/etc", etc_target, true);
        };
    }
}

fn applyBuildMounts(allocator: std.mem.Allocator, session: *const SessionInfo, opts: EnvOptions) EnvError!void {
    const root = if (session.root_path.len > 0 and session.root_path[session.root_path.len - 1] == '/')
        session.root_path[0 .. session.root_path.len - 1]
    else
        session.root_path;

    const base = if (session.base_path.len > 0 and session.base_path[session.base_path.len - 1] == '/')
        session.base_path[0 .. session.base_path.len - 1]
    else
        session.base_path;

    if (opts.workspace) |ws| {
        const work_target = std.fs.path.join(allocator, &.{ root, "work" }) catch {
            return EnvError.OutOfMemory;
        };
        defer allocator.free(work_target);

        try mountBind(ws, work_target, false);
    }

    try mountTmpfsInRoot(allocator, root, "var");
    try mountTmpfsInRoot(allocator, root, "run");

    const etc_gen = std.fs.path.join(allocator, &.{ base, "etc-gen" }) catch {
        return EnvError.OutOfMemory;
    };
    defer allocator.free(etc_gen);

    try generateMinimalEtc(allocator, etc_gen);

    const etc_target = std.fs.path.join(allocator, &.{ root, "etc" }) catch {
        return EnvError.OutOfMemory;
    };
    defer allocator.free(etc_target);

    try mountBind(etc_gen, etc_target, false);

    const dev_target = std.fs.path.join(allocator, &.{ root, "dev" }) catch {
        return EnvError.OutOfMemory;
    };
    defer allocator.free(dev_target);

    try setupMinimalDev(allocator, dev_target);
}

fn mountBind(source: []const u8, target: []const u8, read_only: bool) EnvError!void {
    return mountBindWithOptions(source, target, .{ .read_only = read_only });
}

fn mountBindWithOptions(source: []const u8, target: []const u8, options: BindMountOptions) EnvError!void {
    std.Io.Dir.accessAbsolute(path_mod.currentIo(), source, .{}) catch |err| {
        return switch (err) {
            error.FileNotFound => EnvError.MountSourceMissing,
            error.AccessDenied => EnvError.PermissionDenied,
            else => EnvError.FileSystem,
        };
    };

    const src_c = toCString(source) catch return EnvError.OutOfMemory;
    defer std.heap.page_allocator.free(src_c);

    const tgt_c = toCString(target) catch return EnvError.OutOfMemory;
    defer std.heap.page_allocator.free(tgt_c);

    switch (linux.errno(linux.mount(src_c.ptr, tgt_c.ptr, null, options.bindFlags(), 0))) {
        .SUCCESS => {},
        .PERM, .ACCES => return EnvError.MountRestricted,
        .NOENT => return EnvError.MountSourceMissing,
        else => return EnvError.MountBindError,
    }

    if (options.read_only) {
        switch (linux.errno(linux.mount(null, tgt_c.ptr, null, options.readOnlyFlags(), 0))) {
            .SUCCESS => {},
            .PERM, .ACCES => return EnvError.MountRestricted,
            else => return EnvError.MountBindError,
        }
    }
}

fn mountTmpfs(target: []const u8, options: ?[]const u8) EnvError!void {
    const tgt_c = toCString(target) catch return EnvError.OutOfMemory;
    defer std.heap.page_allocator.free(tgt_c);

    const fs_type = toCString("tmpfs") catch return EnvError.OutOfMemory;
    defer std.heap.page_allocator.free(fs_type);

    const opts_c: ?[:0]u8 = if (options) |o| toCString(o) catch return EnvError.OutOfMemory else null;
    defer if (opts_c) |o| std.heap.page_allocator.free(o);
    const data: usize = if (opts_c) |o| @intFromPtr(o.ptr) else 0;

    const flags: u32 = MS.NODEV | MS.NOSUID;

    if (linux.errno(linux.mount(null, tgt_c.ptr, fs_type.ptr, flags, data)) != .SUCCESS) {
        return EnvError.MountTmpfsError;
    }
}

fn mountTmpfsInRoot(allocator: std.mem.Allocator, root: []const u8, subdir: []const u8) EnvError!void {
    const target = std.fs.path.join(allocator, &.{ root, subdir }) catch {
        return EnvError.OutOfMemory;
    };
    defer allocator.free(target);

    try mountTmpfs(target, "size=1G");
}

fn mountOverlay(target: []const u8, lowerdir: []const u8, upperdir: []const u8, workdir: []const u8) EnvError!void {
    const tgt_c = toCString(target) catch return EnvError.OutOfMemory;
    defer std.heap.page_allocator.free(tgt_c);

    const fs_type = toCString("overlay") catch return EnvError.OutOfMemory;
    defer std.heap.page_allocator.free(fs_type);

    var opts_buf: [1024]u8 = undefined;
    const opts = std.mem.print(&opts_buf, "lowerdir={s},upperdir={s},workdir={s}", .{ lowerdir, upperdir, workdir }) catch {
        return EnvError.OutOfMemory;
    };

    const opts_c = toCString(opts) catch return EnvError.OutOfMemory;
    defer std.heap.page_allocator.free(opts_c);

    const flags: u32 = 0;

    if (linux.errno(linux.mount(null, tgt_c.ptr, fs_type.ptr, flags, @intFromPtr(opts_c.ptr))) != .SUCCESS) {
        return EnvError.MountOverlayError;
    }
}

fn mountProc(allocator: std.mem.Allocator, root: []const u8) EnvError!void {
    const root_clean = if (root.len > 0 and root[root.len - 1] == '/')
        root[0 .. root.len - 1]
    else
        root;

    const target = std.fs.path.join(allocator, &.{ root_clean, "proc" }) catch {
        return EnvError.OutOfMemory;
    };
    defer allocator.free(target);

    const tgt_c = toCString(target) catch return EnvError.OutOfMemory;
    defer std.heap.page_allocator.free(tgt_c);

    const fs_type = toCString("proc") catch return EnvError.OutOfMemory;
    defer std.heap.page_allocator.free(fs_type);

    // A procfs of our own, showing only the processes in this PID namespace.
    // This is deliberately not a bind mount of the host /proc, which would
    // expose the host process table and command lines to anything running in
    // the environment. Mounting proc is permitted here because we hold
    // CAP_SYS_ADMIN in the user namespace that owns this PID namespace, and
    // (thanks to the fork in enterEnv) we are inside that namespace.
    //
    // This fails closed on purpose: falling back to a host bind mount would
    // quietly reintroduce the leak it exists to prevent.
    const flags: u32 = MS.NOSUID | MS.NODEV | MS.NOEXEC;
    switch (linux.errno(linux.mount(fs_type.ptr, tgt_c.ptr, fs_type.ptr, flags, 0))) {
        .SUCCESS => {},
        .PERM, .ACCES => return EnvError.MountRestricted,
        else => return EnvError.MountProcError,
    }
}

/// A device number as mknod(2) takes it: the kernel's `new_encode_dev`, which
/// is what libc's `makedev` produces for any number that fits in 32 bits.
fn makedev(major: u32, minor: u32) linux.dev_t {
    return (minor & 0xff) | ((major & 0xfff) << 8) | ((minor & ~@as(u32, 0xff)) << 12);
}

fn setupMinimalDev(allocator: std.mem.Allocator, dev_path: []const u8) EnvError!void {
    try mountTmpfs(dev_path, "size=64k,mode=755");

    const devices = [_]struct { name: []const u8, major: u32, minor: u32, mode: u16 }{
        .{ .name = "null", .major = DEV_NULL_MAJOR, .minor = DEV_NULL_MINOR, .mode = 0o666 },
        .{ .name = "zero", .major = DEV_ZERO_MAJOR, .minor = DEV_ZERO_MINOR, .mode = 0o666 },
        .{ .name = "random", .major = DEV_RANDOM_MAJOR, .minor = DEV_RANDOM_MINOR, .mode = 0o666 },
        .{ .name = "urandom", .major = DEV_URANDOM_MAJOR, .minor = DEV_URANDOM_MINOR, .mode = 0o666 },
        .{ .name = "tty", .major = DEV_TTY_MAJOR, .minor = DEV_TTY_MINOR, .mode = 0o666 },
    };

    for (devices) |dev| {
        const path = std.fs.path.join(allocator, &.{ dev_path, dev.name }) catch {
            return EnvError.OutOfMemory;
        };
        defer allocator.free(path);

        const path_c = toCString(path) catch return EnvError.OutOfMemory;
        defer std.heap.page_allocator.free(path_c);

        switch (linux.errno(linux.mknod(path_c.ptr, linux.S.IFCHR | dev.mode, makedev(dev.major, dev.minor)))) {
            .SUCCESS, .EXIST => {},
            else => try bindDeviceNode(path, dev.name),
        }
    }

    const io = path_mod.currentIo();
    var dev_dir = std.Io.Dir.openDirAbsolute(io, dev_path, .{}) catch {
        return EnvError.DeviceSetupError;
    };
    defer dev_dir.close(io);

    const links = [_][2][]const u8{
        .{ "/proc/self/fd", "fd" },
        .{ "/proc/self/fd/0", "stdin" },
        .{ "/proc/self/fd/1", "stdout" },
        .{ "/proc/self/fd/2", "stderr" },
    };
    for (links) |link| {
        dev_dir.symLink(io, link[0], link[1], .{}) catch |err| {
            if (err != error.PathAlreadyExists) {
                return EnvError.DeviceSetupError;
            }
        };
    }

    // Mount /dev/shm for POSIX semaphores
    const shm_path = std.fs.path.join(allocator, &.{ dev_path, "shm" }) catch {
        return EnvError.OutOfMemory;
    };
    defer allocator.free(shm_path);
    std.Io.Dir.cwd().createDirPath(io, shm_path) catch return EnvError.DeviceSetupError;
    try mountTmpfs(shm_path, null);
}

fn bindDeviceNode(target: []const u8, name: []const u8) EnvError!void {
    const io = path_mod.currentIo();
    var file = std.Io.Dir.createFileAbsolute(io, target, .{}) catch {
        return EnvError.DeviceSetupError;
    };
    file.close(io);

    var host_path_buf: [256]u8 = undefined;
    const host_path = std.mem.print(&host_path_buf, "/dev/{s}", .{name}) catch {
        return EnvError.OutOfMemory;
    };

    try mountBind(host_path, target, false);
}

fn generateMinimalEtc(allocator: std.mem.Allocator, etc_path: []const u8) EnvError!void {
    const io = path_mod.currentIo();
    std.Io.Dir.cwd().createDirPath(io, etc_path) catch return EnvError.EtcSetupError;

    const passwd_content = "root:x:0:0:root:/root:/bin/sh\nnobody:x:65534:65534:nobody:/nonexistent:/usr/sbin/nologin\n";
    try writeFile(allocator, etc_path, "passwd", passwd_content);

    const group_content = "root:x:0:\nnogroup:x:65534:\n";
    try writeFile(allocator, etc_path, "group", group_content);

    const hosts_content = "127.0.0.1\tlocalhost\n::1\t\tlocalhost\n";
    try writeFile(allocator, etc_path, "hosts", hosts_content);

    if (readHostFile("/etc/resolv.conf", 4096)) |content| {
        defer std.heap.page_allocator.free(content);
        try writeFile(allocator, etc_path, "resolv.conf", content);
    }

    const ssl_certs_path = std.fs.path.join(allocator, &.{ etc_path, "ssl", "certs" }) catch {
        return EnvError.OutOfMemory;
    };
    defer allocator.free(ssl_certs_path);

    std.Io.Dir.cwd().createDirPath(io, ssl_certs_path) catch return EnvError.EtcSetupError;

    if (readHostFile("/etc/ssl/certs/ca-certificates.crt", 1024 * 1024)) |content| {
        defer std.heap.page_allocator.free(content);
        try writeFile(allocator, ssl_certs_path, "ca-certificates.crt", content);
    }
}

fn writeFile(allocator: std.mem.Allocator, dir_path: []const u8, name: []const u8, content: []const u8) EnvError!void {
    const io = path_mod.currentIo();
    const file_path = std.fs.path.join(allocator, &.{ dir_path, name }) catch {
        return EnvError.OutOfMemory;
    };
    defer allocator.free(file_path);

    var file = std.Io.Dir.createFileAbsolute(io, file_path, .{}) catch {
        return EnvError.EtcSetupError;
    };
    defer file.close(io);

    file.writeStreamingAll(io, content) catch {
        return EnvError.EtcSetupError;
    };
}

fn readHostFile(file_path: []const u8, max_size: usize) ?[]u8 {
    return std.Io.Dir.cwd().readFileAlloc(path_mod.currentIo(), file_path, std.heap.page_allocator, .limited(max_size)) catch null;
}

fn chrootAndChdir(root_path: []const u8, cwd: ?[]const u8) EnvError!void {
    const root = if (root_path.len > 0 and root_path[root_path.len - 1] == '/')
        root_path[0 .. root_path.len - 1]
    else
        root_path;

    const root_c = toCString(root) catch return EnvError.OutOfMemory;
    defer std.heap.page_allocator.free(root_c);

    if (linux.errno(linux.chroot(root_c.ptr)) != .SUCCESS) {
        return EnvError.ChrootError;
    }

    const target_cwd = cwd orelse "/";
    const cwd_c = toCString(target_cwd) catch return EnvError.OutOfMemory;
    defer std.heap.page_allocator.free(cwd_c);

    if (linux.errno(linux.chdir(cwd_c.ptr)) != .SUCCESS) {
        return if (cwd != null)
            EnvError.WorkingDirectoryUnavailable
        else
            EnvError.ChrootError;
    }
}

fn dropPrivileges(uid: linux.uid_t, gid: linux.gid_t) EnvError!void {
    if (linux.errno(linux.setresgid(gid, gid, gid)) != .SUCCESS) {
        return EnvError.SetuidError;
    }

    if (linux.errno(linux.setresuid(uid, uid, uid)) != .SUCCESS) {
        return EnvError.SetuidError;
    }
}

fn execCommand(allocator: std.mem.Allocator, command: ?[]const []const u8, env_opt: ?[]const [*:0]const u8) EnvError!void {
    // Always use /bin/sh -l as the default shell in namespace environments.
    // The host's $SHELL (e.g., /bin/bash) likely doesn't exist in the profile.
    // Use -l for login shell to source /etc/profile and ~/.profile.
    var owns_cmd = false;
    const cmd: []const []const u8 = if (command) |c_cmd|
        c_cmd
    else blk: {
        const default_shell = allocator.alloc([]const u8, 2) catch return EnvError.OutOfMemory;
        default_shell[0] = "/bin/sh";
        default_shell[1] = "-l";
        owns_cmd = true;
        break :blk default_shell;
    };
    errdefer if (owns_cmd) allocator.free(cmd);

    if (cmd.len == 0) {
        return EnvError.InvalidInput;
    }

    const argv = allocator.allocSentinel(?[*:0]const u8, cmd.len, null) catch {
        return EnvError.OutOfMemory;
    };
    errdefer allocator.free(argv);

    var allocated_argv: usize = 0;
    errdefer {
        var i: usize = 0;
        while (i < allocated_argv) : (i += 1) {
            if (argv[i]) |ptr| {
                const slice: [:0]const u8 = std.mem.span(ptr);
                allocator.free(@constCast(slice));
            }
        }
    }

    for (cmd, 0..) |arg, i| {
        argv[i] = (allocator.dupeSentinel(u8, arg, 0) catch return EnvError.OutOfMemory).ptr;
        allocated_argv += 1;
    }

    var owned_envp: ?[:null]?[*:0]const u8 = null;
    defer if (owned_envp) |buf| allocator.free(buf);

    const envp: [*:null]const ?[*:0]const u8 = if (env_opt) |e| blk: {
        const buf = allocator.allocSentinel(?[*:0]const u8, e.len, null) catch return EnvError.OutOfMemory;
        for (e, 0..) |entry, i| buf[i] = entry;
        owned_envp = buf;
        break :blk buf.ptr;
    } else @ptrCast(std.c.environ);

    const exec_path = try resolveExecutablePath(allocator, cmd[0], env_opt);
    defer allocator.free(exec_path);

    const exec_path_z = allocator.dupeSentinel(u8, exec_path, 0) catch return EnvError.OutOfMemory;
    defer allocator.free(exec_path_z);

    _ = linux.execve(exec_path_z.ptr, argv.ptr, envp);
    // execve only returns on error. Returning the error runs the errdefer
    // blocks above, which free the argument strings, argv and cmd. Freeing
    // them here as well would free them twice.
    return EnvError.ExecError;
}

fn resolveExecutablePath(
    allocator: std.mem.Allocator,
    arg0: []const u8,
    env_opt: ?[]const [*:0]const u8,
) EnvError![]u8 {
    if (std.mem.indexOfScalar(u8, arg0, '/')) |_| {
        return allocator.dupe(u8, arg0) catch return EnvError.OutOfMemory;
    }

    const path_value = findEnvValue(env_opt, "PATH") orelse "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin";
    var it = std.mem.tokenizeScalar(u8, path_value, ':');
    while (it.next()) |entry| {
        // Only absolute PATH entries can be probed here. accessAbsolute
        // asserts an absolute path, so passing a relative entry through would
        // abort the process instead of just failing to find the executable -
        // and PATH is attacker-adjacent input (recipe env, inherited env).
        if (!std.fs.path.isAbsolute(entry)) continue;

        const candidate = allocator.print("{s}/{s}", .{ entry, arg0 }) catch return EnvError.OutOfMemory;
        errdefer allocator.free(candidate);

        std.Io.Dir.accessAbsolute(path_mod.currentIo(), candidate, .{}) catch {
            allocator.free(candidate);
            continue;
        };
        return candidate;
    }

    return EnvError.ExecError;
}

fn findEnvValue(env_opt: ?[]const [*:0]const u8, key: []const u8) ?[]const u8 {
    const envp = env_opt orelse return null;
    for (envp) |entry| {
        const kv = std.mem.span(entry);
        const sep = std.mem.indexOfScalar(u8, kv, '=') orelse continue;
        if (std.mem.eql(u8, kv[0..sep], key)) return kv[sep + 1 ..];
    }
    return null;
}

fn toCString(s: []const u8) error{OutOfMemory}![:0]u8 {
    var buf = std.heap.page_allocator.alloc(u8, s.len + 1) catch return error.OutOfMemory;
    @memcpy(buf[0..s.len], s);
    buf[s.len] = 0;
    return buf[0..s.len :0];
}

test "toCString converts correctly" {
    const result = try toCString("hello");
    defer std.heap.page_allocator.free(result.ptr[0 .. result.len + 1]);

    try std.testing.expectEqualStrings("hello", result);
    try std.testing.expectEqual(@as(u8, 0), result.ptr[result.len]);
}

test "generateSessionId produces valid hex" {
    const id = generateSessionId();
    try std.testing.expectEqual(@as(usize, 32), id.len);

    for (id) |ch| {
        try std.testing.expect((ch >= '0' and ch <= '9') or (ch >= 'a' and ch <= 'f'));
    }

    const id2 = generateSessionId();
    try std.testing.expect(!std.mem.eql(u8, &id, &id2));
}

test "EnvOptions defaults" {
    const opts = EnvOptions{
        .profile_root = "/mere/profiles/system/current",
    };

    try std.testing.expect(opts.command == null);
    try std.testing.expect(opts.cwd == null);
    try std.testing.expect(opts.workspace == null);
    try std.testing.expect(opts.no_etc_overlay == false);
    try std.testing.expect(opts.env == null);
    try std.testing.expectEqualStrings("/mere", opts.mere_root);
}

test "EnvOptions mere_root can be overridden" {
    const opts = EnvOptions{
        .profile_root = "/custom/root/mere/profiles/shell-abc123/root",
        .mere_root = "/custom/root/mere",
    };

    try std.testing.expectEqualStrings("/custom/root/mere", opts.mere_root);
}

test "cloneHostEnvWithVar injects requested variable" {
    const allocator = std.testing.allocator;

    const envp = try cloneHostEnvWithVar(allocator, "MERE_PROFILE", "zig");
    defer freeOwnedEnv(allocator, envp);

    var found = false;
    for (envp) |entry| {
        const kv = std.mem.span(entry);
        if (std.mem.eql(u8, kv, "MERE_PROFILE=zig")) {
            found = true;
            break;
        }
    }

    try std.testing.expect(found);
}

test "SessionInfo deinit frees memory" {
    const allocator = std.testing.allocator;

    var session = SessionInfo{
        .id = generateSessionId(),
        .base_path = try allocator.dupe(u8, "/tmp/mere/env/test/"),
        .root_path = try allocator.dupe(u8, "/tmp/mere/env/test/root/"),
        .mode = .shell,
        .allocator = allocator,
        // fd -1 is the released state, so deinit is a no-op on the claim.
        .claim = .{ .fd = -1 },
    };

    session.deinit();
    // If deinit works correctly, there should be no memory leaks
    // The testing allocator will detect leaks if any occur
}

test "shell namespace exposes sysfs read-only without host submounts" {
    for (shell_bind_mounts) |mount_info| {
        if (!std.mem.eql(u8, mount_info.source, "/sys")) continue;
        try std.testing.expectEqualStrings("sys", mount_info.target);
        try std.testing.expect(mount_info.options.read_only);
        try std.testing.expectEqual(@as(u32, MS.BIND), mount_info.options.bindFlags());
        try std.testing.expectEqual(
            @as(u32, MS.BIND | MS.REMOUNT | MS.RDONLY | MS.NOSUID | MS.NODEV | MS.NOEXEC),
            mount_info.options.readOnlyFlags(),
        );
        return;
    }
    return error.TestUnexpectedResult;
}

test "makedev encodes device numbers as the kernel decodes them" {
    try std.testing.expectEqual(@as(linux.dev_t, 0x103), makedev(1, 3));
    try std.testing.expectEqual(@as(linux.dev_t, 0x500), makedev(5, 0));
    // Majors above 255 and minors above 255 use the split encoding:
    // minor bits 8-19 move to bits 20-31.
    try std.testing.expectEqual(@as(linux.dev_t, 0x0121_0345), makedev(0x103, 0x1245));
}

test "shell sysfs bind rejects writes and excludes nested mounts" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = path_mod.currentIo();
    try tmp.dir.createDirPath(io, "source/nested");
    try tmp.dir.createDirPath(io, "target");
    try tmp.dir.writeFile(io, .{ .sub_path = "source/marker", .data = "visible" });
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(io, &path_buf);
    const source = try std.fs.path.join(std.testing.allocator, &.{ path_buf[0..path_len], "source" });
    defer std.testing.allocator.free(source);
    const target = try std.fs.path.join(std.testing.allocator, &.{ path_buf[0..path_len], "target" });
    defer std.testing.allocator.free(target);

    const Runner = struct {
        fn enter(ctx: *Context, _: EnvMode, opts: EnvOptions) EnvError!void {
            // All mounts are confined to this forked child's private namespace.
            // The fixture contains no real sysfs knobs or host device state.
            const uid = linux.getuid();
            const gid = linux.getgid();
            switch (linux.errno(linux.unshare(linux.CLONE.NEWUSER))) {
                .SUCCESS => {},
                .PERM, .ACCES => linux.exit_group(77),
                else => |errno| return reportUnshareFailure(ctx, "test user namespace", errno),
            }
            try writeIdMappings(ctx, uid, gid, .{ .uid = uid, .gid = gid });
            try createMountNamespace(ctx);
            try makeMountsPrivate();
            var nested_buf: [std.fs.max_path_bytes]u8 = undefined;
            const nested = std.mem.printSentinel(&nested_buf, "{s}/nested", .{opts.workspace.?}, 0) catch linux.exit_group(2);
            try mountTmpfs(nested, "size=64k,mode=755");
            var sentinel_buf: [std.fs.max_path_bytes]u8 = undefined;
            const sentinel = std.mem.printSentinel(&sentinel_buf, "{s}/sentinel", .{nested}, 0) catch linux.exit_group(3);
            const fd = linux.open(sentinel, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, 0o600);
            if (linux.errno(fd) != .SUCCESS) linux.exit_group(4);
            _ = linux.close(@intCast(fd));

            for (shell_bind_mounts) |mount_info| {
                if (!std.mem.eql(u8, mount_info.source, "/sys")) continue;
                try mountBindWithOptions(opts.workspace.?, opts.profile_root, mount_info.options);
                var marker_buf: [std.fs.max_path_bytes]u8 = undefined;
                const marker = std.mem.printSentinel(&marker_buf, "{s}/marker", .{opts.profile_root}, 0) catch linux.exit_group(5);
                const readable = linux.open(marker, .{ .ACCMODE = .RDONLY }, 0);
                if (linux.errno(readable) != .SUCCESS) linux.exit_group(6);
                _ = linux.close(@intCast(readable));
                const writable = linux.open(marker, .{ .ACCMODE = .WRONLY }, 0);
                switch (linux.errno(writable)) {
                    .SUCCESS => {
                        _ = linux.close(@intCast(writable));
                        linux.exit_group(7);
                    },
                    .ROFS => {},
                    else => linux.exit_group(8),
                }
                var hidden_buf: [std.fs.max_path_bytes]u8 = undefined;
                const hidden = std.mem.printSentinel(&hidden_buf, "{s}/nested/sentinel", .{opts.profile_root}, 0) catch linux.exit_group(9);
                const child = linux.open(hidden, .{ .ACCMODE = .RDONLY }, 0);
                switch (linux.errno(child)) {
                    .SUCCESS => {
                        _ = linux.close(@intCast(child));
                        linux.exit_group(10);
                    },
                    .NOENT => {},
                    else => linux.exit_group(11),
                }
                return;
            }
            linux.exit_group(12);
        }
    };
    var ctx = Context.init(std.testing.allocator, "/test");
    defer ctx.deinit();
    const status = try forkAndEnterEnvWith(&ctx, .shell, .{
        .profile_root = target,
        .workspace = source,
    }, Runner.enter);
    if (status == 77) return error.SkipZigTest;
    try std.testing.expectEqual(@as(u8, 0), status);
}

test "shell namespace keeps existing writable recursive bind mounts" {
    const expected = [_][]const u8{ "/home", "/var", "/run", "/dev" };
    for (expected) |source| {
        var found = false;
        for (shell_bind_mounts) |mount_info| {
            if (!std.mem.eql(u8, source, mount_info.source)) continue;
            found = true;
            try std.testing.expect(!mount_info.options.read_only);
            try std.testing.expectEqual(@as(u32, MS.BIND | MS.REC), mount_info.options.bindFlags());
        }
        try std.testing.expect(found);
    }
}

test "EnvMode enum values" {
    try std.testing.expectEqual(EnvMode.shell, EnvMode.shell);
    try std.testing.expectEqual(EnvMode.build, EnvMode.build);
    try std.testing.expect(EnvMode.shell != EnvMode.build);
}

test "insideIdentity preserves user identity for build mode by default" {
    const identity = insideIdentity(.build, false, 1000, 1000);
    try std.testing.expectEqual(@as(linux.uid_t, 1000), identity.uid);
    try std.testing.expectEqual(@as(linux.uid_t, 1000), identity.gid);
}

test "insideIdentity maps build mode to root when explicitly requested" {
    const identity = insideIdentity(.build, true, 1000, 1000);
    try std.testing.expectEqual(@as(linux.uid_t, 0), identity.uid);
    try std.testing.expectEqual(@as(linux.uid_t, 0), identity.gid);
}

test "insideIdentity preserves user identity for shell mode" {
    const identity = insideIdentity(.shell, true, 1001, 1002);
    try std.testing.expectEqual(@as(linux.uid_t, 1001), identity.uid);
    try std.testing.expectEqual(@as(linux.uid_t, 1002), identity.gid);
}

test "validateInputs returns ProfileNotFound for nonexistent profile" {
    const opts = EnvOptions{
        .profile_root = "/nonexistent/path/that/does/not/exist",
    };

    const result = validateInputs(opts, .shell);
    try std.testing.expectError(EnvError.ProfileNotFound, result);
}

test "validateInputs returns WorkspaceNotFound for build mode with nonexistent workspace" {
    // Create a temporary directory for profile_root
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const tmp_path_len = tmp_dir.dir.realPath(path_mod.currentIo(), &path_buf) catch unreachable;
    const tmp_path = path_buf[0..tmp_path_len];

    const opts = EnvOptions{
        .profile_root = tmp_path,
        .workspace = "/nonexistent/workspace/path",
    };

    const result = validateInputs(opts, .build);
    try std.testing.expectError(EnvError.WorkspaceNotFound, result);
}

test "validateInputs succeeds for valid shell mode options" {
    // Create a temporary directory for profile_root
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const tmp_path_len = tmp_dir.dir.realPath(path_mod.currentIo(), &path_buf) catch unreachable;
    const tmp_path = path_buf[0..tmp_path_len];

    const opts = EnvOptions{
        .profile_root = tmp_path,
    };

    // Should succeed
    try validateInputs(opts, .shell);
}

test "validateInputs succeeds for valid build mode options with workspace" {
    // Create temporary directories for profile_root and workspace
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const tmp_path_len = tmp_dir.dir.realPath(path_mod.currentIo(), &path_buf) catch unreachable;
    const tmp_path = path_buf[0..tmp_path_len];

    // Create workspace subdirectory
    try tmp_dir.dir.createDir(path_mod.currentIo(), "workspace", .default_dir);
    const workspace_path = std.fs.path.join(std.testing.allocator, &.{ tmp_path, "workspace" }) catch unreachable;
    defer std.testing.allocator.free(workspace_path);

    const opts = EnvOptions{
        .profile_root = tmp_path,
        .workspace = workspace_path,
    };

    // Should succeed
    try validateInputs(opts, .build);
}

test "validateInputs rejects relative cwd" {
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const tmp_path_len = tmp_dir.dir.realPath(path_mod.currentIo(), &path_buf) catch unreachable;
    const tmp_path = path_buf[0..tmp_path_len];

    const opts = EnvOptions{
        .profile_root = tmp_path,
        .cwd = "relative/path",
    };

    const result = validateInputs(opts, .shell);
    try std.testing.expectError(EnvError.InvalidInput, result);
}

test "validateInputs allows null workspace in build mode" {
    // Create a temporary directory for profile_root
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const tmp_path_len = tmp_dir.dir.realPath(path_mod.currentIo(), &path_buf) catch unreachable;
    const tmp_path = path_buf[0..tmp_path_len];

    const opts = EnvOptions{
        .profile_root = tmp_path,
        .workspace = null, // No workspace
    };

    // Should succeed - workspace is optional
    try validateInputs(opts, .build);
}

test "generateSessionId produces unique IDs" {
    var ids: [10][32]u8 = undefined;

    for (&ids) |*id| {
        id.* = generateSessionId();
    }

    // Verify all IDs are unique
    for (ids, 0..) |id1, i| {
        for (ids[i + 1 ..]) |id2| {
            try std.testing.expect(!std.mem.eql(u8, &id1, &id2));
        }
    }
}

test "toCString handles empty string" {
    const result = try toCString("");
    defer std.heap.page_allocator.free(result.ptr[0 .. result.len + 1]);

    try std.testing.expectEqual(@as(usize, 0), result.len);
    try std.testing.expectEqual(@as(u8, 0), result.ptr[0]);
}

test "toCString handles string with special characters" {
    const input = "hello\nworld\ttab";
    const result = try toCString(input);
    defer std.heap.page_allocator.free(result.ptr[0 .. result.len + 1]);

    try std.testing.expectEqualStrings(input, result);
    try std.testing.expectEqual(@as(u8, 0), result.ptr[result.len]);
}

test "bindDeviceNode fails when bind mount fails" {
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const tmp_path_len = try tmp_dir.dir.realPath(path_mod.currentIo(), &path_buf);
    const tmp_path = path_buf[0..tmp_path_len];
    const target = try std.fs.path.join(std.testing.allocator, &.{ tmp_path, "dev-node" });
    defer std.testing.allocator.free(target);

    // Use a guaranteed-nonexistent host device path segment to force bind failure.
    try std.testing.expectError(EnvError.MountSourceMissing, bindDeviceNode(target, "__definitely_missing_device__"));
}

test "forkAndEnterEnv returns typed setup failure without script output" {
    var test_ctx = Context.init(std.testing.allocator, "/test");
    defer test_ctx.deinit();
    const Capture = struct {
        bytes: [512]u8 = undefined,
        len: usize = 0,
        fn handle(ctx: *anyopaque, bytes: []const u8, is_stderr: bool) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (!is_stderr) return;
            const n = @min(bytes.len, self.bytes.len - self.len);
            @memcpy(self.bytes[self.len..][0..n], bytes[0..n]);
            self.len += n;
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(path_mod.currentIo(), &path_buf);
    const missing = try std.fs.path.join(std.testing.allocator, &.{ path_buf[0..len], "missing-profile" });
    defer std.testing.allocator.free(missing);
    var capture: Capture = .{};
    try std.testing.expectError(EnvError.ProfileNotFound, forkAndEnterEnv(&test_ctx, .build, .{
        .profile_root = missing,
        .output_handler = .{ .ctx = &capture, .handleFn = Capture.handle },
    }));
    try std.testing.expectEqual(@as(usize, 0), capture.len);
}

test "forkAndEnterEnv preserves command exit status across exec" {
    const Runner = struct {
        fn enter(enter_ctx: *Context, _: EnvMode, _: EnvOptions) EnvError!void {
            try execCommand(enter_ctx.allocator, &.{ "/bin/sh", "-c", "exit 7" }, null);
        }
    };
    var ctx = Context.init(std.testing.allocator, "/test");
    defer ctx.deinit();
    const status = try forkAndEnterEnvWith(&ctx, .build, .{
        .profile_root = "/",
    }, Runner.enter);
    try std.testing.expectEqual(@as(u8, 7), status);
}

test "reportUnshareFailure names the operation and errno, and hints only for restrictions" {
    var ctx = Context.init(std.testing.allocator, "/test");
    defer ctx.deinit();

    // The errno is supplied, not produced by a real unshare call: whether a
    // sandbox answers EPERM or EINVAL for a given call is up to its policy.
    try std.testing.expectEqual(EnvError.UnshareError, reportUnshareFailure(&ctx, "test namespace", .INVAL));
    const invalid = ctx.getDiagnosticContext();
    try std.testing.expectEqualStrings("test namespace", invalid.subject.?);
    try std.testing.expectEqualStrings("unshare failed: INVAL", invalid.details.?);

    try std.testing.expectEqual(EnvError.UnshareError, reportUnshareFailure(&ctx, "user namespace", .PERM));
    const denied = ctx.getDiagnosticContext();
    try std.testing.expectEqualStrings("user namespace", denied.subject.?);
    try std.testing.expect(std.mem.startsWith(u8, denied.details.?, "unshare failed: PERM; "));
    try std.testing.expect(std.mem.indexOf(u8, denied.details.?, "restricting user namespaces") != null);
}

test "unshareRestricted treats permission and namespace-limit errors as environment restrictions" {
    try std.testing.expect(unshareRestricted(.PERM));
    try std.testing.expect(unshareRestricted(.ACCES));
    try std.testing.expect(unshareRestricted(.NOSPC));
    try std.testing.expect(!unshareRestricted(.INVAL));
    try std.testing.expect(!unshareRestricted(.NOMEM));
}

test "failNamespaceSetup adds the environment hint only for permission denials" {
    var ctx = Context.init(std.testing.allocator, "/test");
    defer ctx.deinit();

    try std.testing.expectEqual(EnvError.UidMapError, failNamespaceSetup(&ctx, EnvError.UidMapError, "/proc/self/uid_map", "write", "AccessDenied", true));
    const denied = ctx.getDiagnosticContext();
    try std.testing.expectEqualStrings("/proc/self/uid_map", denied.subject.?);
    try std.testing.expect(std.mem.startsWith(u8, denied.details.?, "write failed: AccessDenied"));
    try std.testing.expect(std.mem.indexOf(u8, denied.details.?, "restricting user namespaces") != null);
    try std.testing.expect(std.mem.indexOf(u8, denied.details.?, "not affected") != null);

    try std.testing.expectEqual(EnvError.GidMapError, failNamespaceSetup(&ctx, EnvError.GidMapError, "/proc/self/gid_map", "open", "FileNotFound", false));
    const other = ctx.getDiagnosticContext();
    try std.testing.expectEqualStrings("open failed: FileNotFound", other.details.?);
}

test "writeIdMapFile reports the path and cause when the map cannot be opened" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(path_mod.currentIo(), &path_buf);
    const missing = try std.fs.path.join(std.testing.allocator, &.{ path_buf[0..len], "no_such_uid_map" });
    defer std.testing.allocator.free(missing);

    var ctx = Context.init(std.testing.allocator, "/test");
    defer ctx.deinit();

    try std.testing.expectError(EnvError.UidMapError, writeIdMapFile(&ctx, missing, "0 1000 1\n", EnvError.UidMapError));
    const diag = ctx.getDiagnosticContext();
    try std.testing.expectEqualStrings(missing, diag.subject.?);
    try std.testing.expectEqualStrings("open failed: FileNotFound", diag.details.?);
}

test "execCommand returns ExecError without freeing its argument vector twice" {
    // The path is absolute and does not exist, so execve fails and returns.
    try std.testing.expectError(EnvError.ExecError, execCommand(std.testing.allocator, &.{ "/nonexistent-dir/definitely-not-here", "arg" }, null));
}

test "setup failure report round-trips name, subject and details" {
    var buf: [setup_report_max]u8 = undefined;
    const report = encodeSetupFailure(&buf, "UidMapError", "/proc/self/uid_map", "write failed: AccessDenied");
    const failure = decodeSetupFailure(report);
    try std.testing.expectEqualStrings("UidMapError", failure.name);
    try std.testing.expectEqualStrings("/proc/self/uid_map", failure.subject.?);
    try std.testing.expectEqualStrings("write failed: AccessDenied", failure.details.?);
}

test "setup failure report with no context is just the error name" {
    var buf: [setup_report_max]u8 = undefined;
    const report = encodeSetupFailure(&buf, "ForkError", null, null);
    try std.testing.expectEqualStrings("ForkError", report);
    const failure = decodeSetupFailure(report);
    try std.testing.expectEqualStrings("ForkError", failure.name);
    try std.testing.expect(failure.subject == null);
    try std.testing.expect(failure.details == null);
}

test "setup failure report keeps the error name when the text is too long" {
    var buf: [setup_report_max]u8 = undefined;
    const long = repeat("x", (setup_report_max * 2));
    const report = encodeSetupFailure(&buf, "MountBindError", long, long);
    try std.testing.expect(report.len <= setup_report_max);
    const failure = decodeSetupFailure(report);
    try std.testing.expectEqualStrings("MountBindError", failure.name);
    try std.testing.expect(failure.subject != null);
}

test "forkAndEnterEnv returns the child's subject and details to the parent context" {
    const Runner = struct {
        fn enter(enter_ctx: *Context, _: EnvMode, _: EnvOptions) EnvError!void {
            return enter_ctx.failFmt(EnvError.UidMapError, "/proc/self/uid_map", "write failed: {s}", .{"AccessDenied"});
        }
    };
    var ctx = Context.init(std.testing.allocator, "/test");
    defer ctx.deinit();
    // Context the parent already holds must not leak into the child's report.
    ctx.setDiagnosticContext("stale-subject", "stale details");

    try std.testing.expectError(EnvError.UidMapError, forkAndEnterEnvWith(&ctx, .build, .{ .profile_root = "/" }, Runner.enter));
    const diag = ctx.getDiagnosticContext();
    try std.testing.expectEqualStrings("/proc/self/uid_map", diag.subject.?);
    try std.testing.expectEqualStrings("write failed: AccessDenied", diag.details.?);
}

test "forkAndEnterEnv leaves the parent context alone when the child reports nothing" {
    const Runner = struct {
        fn enter(_: *Context, _: EnvMode, _: EnvOptions) EnvError!void {
            return EnvError.ForkError;
        }
    };
    var ctx = Context.init(std.testing.allocator, "/test");
    defer ctx.deinit();
    ctx.setDiagnosticContext("parent-subject", "parent details");

    try std.testing.expectError(EnvError.ForkError, forkAndEnterEnvWith(&ctx, .build, .{ .profile_root = "/" }, Runner.enter));
    const diag = ctx.getDiagnosticContext();
    try std.testing.expectEqualStrings("parent-subject", diag.subject.?);
    try std.testing.expectEqualStrings("parent details", diag.details.?);
}

test "reportedDetails tells new details from the ones held before" {
    var ctx = Context.init(std.testing.allocator, "/test");
    defer ctx.deinit();

    try std.testing.expect(!reportedDetails(&ctx, null));
    ctx.setDiagnosticContext("a", "first");
    const first = ctx.getDiagnosticContext().details;
    try std.testing.expect(!reportedDetails(&ctx, first));
    try std.testing.expect(reportedDetails(&ctx, null));
    ctx.setDiagnosticContext("b", "second");
    try std.testing.expect(reportedDetails(&ctx, first));
}

test "every EnvError has a friendly message" {
    // A user must never see "unknown error" for a namespace failure.
    inline for (@typeInfo(EnvError).error_set.error_names.?) |error_name| {
        const msg = errors.getUserFriendlyMessage(@field(EnvError, error_name));
        std.testing.expect(!std.mem.eql(u8, msg, "unknown error")) catch |err| {
            std.debug.print("EnvError.{s} has no friendly message\n", .{error_name});
            return err;
        };
    }
}

test "validateInputs rejects no_network for a shell" {
    // `mere install` runs from inside a shell and needs the network.
    try std.testing.expectError(EnvError.InvalidInput, validateInputs(.{ .profile_root = "/", .no_network = true }, .shell));
    try validateInputs(.{ .profile_root = "/", .no_network = true }, .build);
    try validateInputs(.{ .profile_root = "/" }, .shell);
}

test "network namespace keeps loopback and blocks every other destination" {
    const Runner = struct {
        fn exitCode(comptime code: u8) noreturn {
            linux.exit_group(code);
        }

        fn enter(ctx: *Context, _: EnvMode, _: EnvOptions) EnvError!void {
            const uid = linux.getuid();
            const gid = linux.getgid();
            switch (linux.errno(linux.unshare(linux.CLONE.NEWUSER))) {
                .SUCCESS => {},
                .PERM, .ACCES, .NOSPC => linux.exit_group(77),
                else => |errno| return reportUnshareFailure(ctx, "test user namespace", errno),
            }
            try writeIdMappings(ctx, uid, gid, .{ .uid = uid, .gid = gid });
            switch (linux.errno(linux.unshare(linux.CLONE.NEWNET))) {
                .SUCCESS => {},
                .PERM, .ACCES, .NOSPC => linux.exit_group(77),
                else => |errno| return reportUnshareFailure(ctx, "test network namespace", errno),
            }
            try bringUpLoopback(ctx);

            // A listener on 127.0.0.1 and a connection to it both work.
            const listener_rc = linux.socket(linux.AF.INET, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0);
            if (linux.errno(listener_rc) != .SUCCESS) exitCode(2);
            const listener: linux.fd_t = @intCast(listener_rc);
            var bind_addr = linux.sockaddr.in{
                .port = std.mem.nativeToBig(u16, 0),
                .addr = std.mem.nativeToBig(u32, 0x7f000001),
            };
            if (linux.errno(linux.bind(listener, @ptrCast(&bind_addr), @sizeOf(linux.sockaddr.in))) != .SUCCESS) exitCode(3);
            if (linux.errno(linux.listen(listener, 1)) != .SUCCESS) exitCode(4);
            var bound: linux.sockaddr.in = undefined;
            var bound_len: linux.socklen_t = @sizeOf(linux.sockaddr.in);
            if (linux.errno(linux.getsockname(listener, @ptrCast(&bound), &bound_len)) != .SUCCESS) exitCode(5);

            const client_rc = linux.socket(linux.AF.INET, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0);
            if (linux.errno(client_rc) != .SUCCESS) exitCode(6);
            const client: linux.fd_t = @intCast(client_rc);
            if (linux.errno(linux.connect(client, &bound, @sizeOf(linux.sockaddr.in))) != .SUCCESS) exitCode(7);

            // Anything else has no route.
            const outbound_rc = linux.socket(linux.AF.INET, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0);
            if (linux.errno(outbound_rc) != .SUCCESS) exitCode(8);
            const outbound: linux.fd_t = @intCast(outbound_rc);
            const documentation_addr = linux.sockaddr.in{
                .port = std.mem.nativeToBig(u16, 9),
                .addr = std.mem.nativeToBig(u32, 0xc0000201), // 192.0.2.1, reserved for documentation
            };
            if (linux.errno(linux.connect(outbound, &documentation_addr, @sizeOf(linux.sockaddr.in))) != .NETUNREACH) exitCode(9);
            exitCode(0);
        }
    };
    var ctx = Context.init(std.testing.allocator, "/test");
    defer ctx.deinit();
    const status = try forkAndEnterEnvWith(&ctx, .build, .{ .profile_root = "/" }, Runner.enter);
    if (status == 77) return error.SkipZigTest;
    try std.testing.expectEqual(@as(u8, 0), status);
}

test "EnvError covers all error cases" {
    // Verify that we can create all error types
    const all_errors = [_]EnvError{
        EnvError.OutOfMemory,
        EnvError.FileSystem,
        EnvError.PermissionDenied,
        EnvError.UserNamespacesDisabled,
        EnvError.OverlayFsUnavailable,
        EnvError.ProfileNotFound,
        EnvError.WorkspaceNotFound,
        EnvError.SessionSetupError,
        EnvError.SyntheticRootSetupError,
        EnvError.DeviceSetupError,
        EnvError.EtcSetupError,
        EnvError.WorkingDirectoryUnavailable,
        EnvError.InvalidInput,
        EnvError.UnshareError,
        EnvError.MountPrivateError,
        EnvError.MountRestricted,
        EnvError.MountSourceMissing,
        EnvError.MountBindError,
        EnvError.MountTmpfsError,
        EnvError.MountProcError,
        EnvError.MountOverlayError,
        EnvError.ChrootError,
        EnvError.SetuidError,
        EnvError.ExecError,
        EnvError.UidMapError,
        EnvError.GidMapError,
        EnvError.NetworkSetupError,
        EnvError.ForkError,
        EnvError.MknodError,
    };

    // Just verify we can iterate through all error types
    try std.testing.expectEqual(@as(usize, 29), all_errors.len);
}

test "buildEnvBasePath uses explicit XDG runtime dir when provided" {
    const allocator = std.testing.allocator;

    const path = try buildEnvBasePath(allocator, "/tmp/xdg-runtime");
    defer allocator.free(path);

    try std.testing.expectEqualStrings("/tmp/xdg-runtime/mere-env", path);
}

test "buildEnvBasePath falls back to /tmp when XDG runtime dir is missing" {
    const allocator = std.testing.allocator;

    const path = try buildEnvBasePath(allocator, null);
    defer allocator.free(path);

    // uid-scoped so the fallback in world-writable /tmp cannot be claimed by
    // whichever user happens to run mere first.
    const expected = try allocator.print("/tmp/mere-env-{d}", .{linux.geteuid()});
    defer allocator.free(expected);
    try std.testing.expectEqualStrings(expected, path);
}

test "createSessionAtBase creates a session under the requested base" {
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const tmp_path_len = try tmp_dir.dir.realPath(path_mod.currentIo(), &path_buf);
    const tmp_path = path_buf[0..tmp_path_len];
    const base = try std.fs.path.join(std.testing.allocator, &.{ tmp_path, "mere-env" });
    defer std.testing.allocator.free(base);

    var session = try createSessionAtBase(std.testing.allocator, .shell, base);
    defer session.deinit();

    try std.testing.expect(std.mem.startsWith(u8, session.base_path, base));
    try std.testing.expect(std.fs.path.isAbsolute(session.root_path));
}

// Regression: resolveExecutablePath built candidates from PATH entries and
// handed them to std.Io.Dir.accessAbsolute, which asserts the path is
// absolute. A single relative PATH element therefore aborted the process
// ("reached unreachable code") rather than just failing the lookup - and PATH
// here comes from the recipe/inherited environment.
test "resolveExecutablePath skips relative PATH entries instead of aborting" {
    const alloc = std.testing.allocator;
    const env = [_][*:0]const u8{"PATH=relative/dir:/bin"};

    // Must not panic. Either it finds /bin/sh on this host or it reports
    // ExecError; both are acceptable, aborting is not.
    if (resolveExecutablePath(alloc, "sh", env[0..])) |resolved| {
        defer alloc.free(resolved);
        try std.testing.expect(std.fs.path.isAbsolute(resolved));
    } else |err| {
        try std.testing.expectEqual(EnvError.ExecError, err);
    }
}

test "resolveExecutablePath reports ExecError when PATH has only relative entries" {
    const alloc = std.testing.allocator;
    const env = [_][*:0]const u8{"PATH=bin:./sbin:../usr/bin"};
    try std.testing.expectError(EnvError.ExecError, resolveExecutablePath(alloc, "sh", env[0..]));
}

test "resolveExecutablePath honors an explicit path in arg0" {
    const alloc = std.testing.allocator;
    const env = [_][*:0]const u8{"PATH=/nonexistent"};
    const resolved = try resolveExecutablePath(alloc, "/bin/sh", env[0..]);
    defer alloc.free(resolved);
    try std.testing.expectEqualStrings("/bin/sh", resolved);
}

test "waitForExitStatus decodes a normal exit code" {
    // 0x0500 is the wait status for exit(5): low 7 bits clear, code in 8-15.
    try std.testing.expectEqual(@as(u8, 5), decodeWaitStatus(0x0500));
    try std.testing.expectEqual(@as(u8, 0), decodeWaitStatus(0x0000));
    // Killed by SIGKILL (9): low bits non-zero, reported as 128.
    try std.testing.expectEqual(@as(u8, 128), decodeWaitStatus(9));
}

// Regression: the session base used to be a shared "/tmp/mere/env" created
// with default 0755 permissions. In a world-writable directory that means the
// first user to run mere owns the tree and every other user is locked out, and
// whoever creates it first chooses where other users' session trees live -
// including the overlayfs upperdir that backs /etc inside `mere shell`.
test "ensurePrivateBaseDir creates the base owner-only" {
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const tmp_len = try tmp_dir.dir.realPath(path_mod.currentIo(), &buf);
    const base = try std.fs.path.join(std.testing.allocator, &.{ buf[0..tmp_len], "mere-env" });
    defer std.testing.allocator.free(base);

    try ensurePrivateBaseDir(base);

    var dir = try path_mod.openExistingDir(base);
    defer dir.close(path_mod.currentIo());
    const stat = try dir.stat(path_mod.currentIo());
    try std.testing.expectEqual(@as(u32, 0o700), stat.permissions.toMode() & 0o777);

    // Idempotent: a second call on our own correctly-moded directory succeeds.
    try ensurePrivateBaseDir(base);
}

test "ensurePrivateBaseDir rejects a group- or world-accessible base" {
    if (std.os.linux.geteuid() == 0) return error.SkipZigTest;

    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const tmp_len = try tmp_dir.dir.realPath(path_mod.currentIo(), &buf);
    const base = try std.fs.path.join(std.testing.allocator, &.{ buf[0..tmp_len], "loose" });
    defer std.testing.allocator.free(base);

    try tmp_dir.dir.createDirPath(path_mod.currentIo(), "loose");
    var loose = try tmp_dir.dir.openDir(path_mod.currentIo(), "loose", .{ .iterate = true });
    defer loose.close(path_mod.currentIo());
    try loose.setPermissions(path_mod.currentIo(), .fromMode(0o777));

    try std.testing.expectError(EnvError.SessionSetupError, ensurePrivateBaseDir(base));
}

test "ensurePrivateBaseDir rejects a symlink standing in for the base" {
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const tmp_len = try tmp_dir.dir.realPath(path_mod.currentIo(), &buf);
    const tmp_path = buf[0..tmp_len];

    const real = try std.fs.path.join(std.testing.allocator, &.{ tmp_path, "elsewhere" });
    defer std.testing.allocator.free(real);
    try path_mod.ensureDirExists(real);

    try tmp_dir.dir.symLink(path_mod.currentIo(), real, "mere-env", .{});

    const base = try std.fs.path.join(std.testing.allocator, &.{ tmp_path, "mere-env" });
    defer std.testing.allocator.free(base);

    try std.testing.expectError(EnvError.SessionSetupError, ensurePrivateBaseDir(base));
}

test "createSessionAtBase refuses a base it does not own the permissions on" {
    if (std.os.linux.geteuid() == 0) return error.SkipZigTest;

    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const tmp_len = try tmp_dir.dir.realPath(path_mod.currentIo(), &buf);
    const base = try std.fs.path.join(std.testing.allocator, &.{ buf[0..tmp_len], "shared" });
    defer std.testing.allocator.free(base);

    try tmp_dir.dir.createDirPath(path_mod.currentIo(), "shared");
    var shared = try tmp_dir.dir.openDir(path_mod.currentIo(), "shared", .{ .iterate = true });
    defer shared.close(path_mod.currentIo());
    try shared.setPermissions(path_mod.currentIo(), .fromMode(0o777));

    try std.testing.expectError(
        EnvError.SessionSetupError,
        createSessionAtBase(std.testing.allocator, .shell, base),
    );
}
