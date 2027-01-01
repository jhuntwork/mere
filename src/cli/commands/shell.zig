const std = @import("std");
const mere = @import("mere");
const types = @import("../types.zig");
const command = @import("../command.zig");
const MereError = mere.errors.MereError;
const namespace = mere.namespace;
const emit = mere.ui.emit;
const profile = mere.profile;
const profile_cmd = @import("profile.zig");
const path = mere.path;

const shell_meta = command.CommandMeta{
    .group = "Package Management",
    .order = 50,
    .name = "shell",
    .description = "Enter an interactive shell or run a command with a selected profile",
    .args = &[_]types.Arg{},
    .flags = &[_]types.Flag{
        .{
            .name = "profile",
            .short = 'p',
            .description = "Profile name to enter",
            .flag_type = .string,
            .value_name = "name",
        },
        .{
            .name = "no-etc-overlay",
            .description = "Bind mount /etc read-only instead of using overlayfs",
            .flag_type = .bool,
        },
    },
    .examples = &[_]types.Example{
        .{ .command = "mere shell -p dev", .description = "Enter a shell with the packages of the profile named dev" },
        .{ .command = "mere shell -p dev -- make check", .description = "Run one command with them" },
    },
};

fn handleShell(ctx: *mere.Context, args: *const types.ParsedArgs) MereError!types.CommandResult {
    const no_etc_overlay = args.getBool("no-etc-overlay");
    if (args.positional.len > 1) {
        return types.CommandResult{
            .success = false,
            .exit_code = 2,
            .message = try ctx.allocator.dupe(
                u8,
                "unexpected positional arguments; use `mere shell [profile.kdl] -- <command> [args...]`",
            ),
        };
    }

    // Profile resolution order:
    // 1. --profile/-p flag (existing named profile)
    // 2. positional arg (path to profile.kdl file)
    // 3. profile.kdl in current directory
    const profile_name = resolveProfileName(ctx, args) catch |err| {
        if (err == error.OutOfMemory) return MereError.OutOfMemory;
        if (err == error.NoProfileSelected) {
            return types.CommandResult{
                .success = false,
                .exit_code = 2,
                .message = try ctx.allocator.dupe(
                    u8,
                    "No profile selected. Use `mere shell --profile <name>` or place a profile.kdl in the current directory.",
                ),
            };
        }
        return try command.errorResult(ctx, err, "Failed to resolve profile");
    };
    defer ctx.allocator.free(profile_name);

    const profile_root = resolveProfileRoot(ctx, profile_name) catch |err| {
        // A broken or unreadable profile left a record naming why.
        const explained = if (ctx.diagnostic_context) |record|
            (if (record.err) |bound| bound == err else false)
        else
            false;
        if (!explained) {
            const diag_ctx = mere.errors.DiagnosticContext.init()
                .withSubject(profile_name)
                .withDetails("failed to resolve profile path");
            ctx.withDiagnosticContext(diag_ctx);
        }

        return try command.errorResult(ctx, err, null);
    };
    defer ctx.allocator.free(profile_root);

    const invocation_cwd = std.process.currentPathAlloc(path.currentIo(), ctx.allocator) catch |err| {
        return try command.errorResult(ctx, err, "Failed to resolve current working directory");
    };
    defer ctx.allocator.free(invocation_cwd);

    const shell_env = namespace.cloneHostEnvWithVar(ctx.allocator, "MERE_PROFILE", profile_name) catch |err| {
        return try command.errorResult(ctx, err, "Failed to prepare shell environment");
    };
    defer namespace.freeOwnedEnv(ctx.allocator, shell_env);

    // Set diagnostic context - the subject is the profile being entered
    const diag_ctx = mere.errors.DiagnosticContext.init()
        .withSubject(profile_root);
    ctx.withDiagnosticContext(diag_ctx);

    std.Io.Dir.accessAbsolute(path.currentIo(), profile_root, .{}) catch |err| {
        const failure = switch (err) {
            error.FileNotFound => ctx.failWith(err, .{ .code = .profile_not_found, .subject = profile_name }, "{s} does not exist", .{profile_root}),
            else => ctx.fail(err, profile_root, null),
        };
        return try command.errorResult(ctx, failure, "profile not found");
    };

    const mere_root_path = std.fs.path.join(ctx.allocator, &.{ ctx.root_path, "mere" }) catch |err| {
        return try command.errorResult(ctx, err, "Failed to build mere root path");
    };
    defer ctx.allocator.free(mere_root_path);

    const opts = namespace.EnvOptions{
        .profile_root = profile_root,
        .command = if (args.passthrough.len > 0) args.passthrough else null,
        .cwd = invocation_cwd,
        .workspace = null,
        .no_etc_overlay = no_etc_overlay,
        .env = shell_env,
        .mere_root = mere_root_path,
    };

    // Error boundary: catch all errors and map them to user-friendly messages at CLI boundary
    const exit = namespace.forkAndEnterShell(ctx, opts) catch |err| {
        // Get specific error details for namespace errors
        const details: []const u8 = switch (err) {
            namespace.EnvError.UserNamespacesDisabled => "enable with: sysctl -w kernel.unprivileged_userns_clone=1",
            namespace.EnvError.OverlayFsUnavailable => "try --no-etc-overlay flag",
            namespace.EnvError.SessionSetupError => "could not create a session directory under $XDG_RUNTIME_DIR/mere-env or /tmp/mere-env-$UID; if one already exists it must be a directory you own with no group or other access",
            namespace.EnvError.SyntheticRootSetupError => "failed to build synthetic root for the selected profile",
            namespace.EnvError.DeviceSetupError => "failed to set up /dev inside the namespace",
            namespace.EnvError.EtcSetupError => "failed to generate the namespace /etc overlay",
            namespace.EnvError.WorkingDirectoryUnavailable => "requested working directory is not available inside the namespace",
            namespace.EnvError.MountRestricted => "bind mounts are restricted in this environment; sandbox or kernel policy is blocking mount(2)",
            namespace.EnvError.MountSourceMissing => "bind mount source path is missing",
            namespace.EnvError.MountBindError => "bind mount syscall failed after validating the source path",
            namespace.EnvError.MountTmpfsError => "tmpfs mount failed",
            namespace.EnvError.MountOverlayError => "overlay mount failed - try --no-etc-overlay flag",
            namespace.EnvError.MountProcError => "proc mount failed",
            namespace.EnvError.MountPrivateError => "failed to make mounts private",
            namespace.EnvError.ChrootError => "chroot failed",
            namespace.EnvError.ExecError => "shell not found or not executable - check /bin/sh exists in profile",
            namespace.EnvError.FileSystem => "filesystem error",
            else => @errorName(err),
        };

        // Namespace setup reports the failing operation, path and cause through
        // the context. Keep that, and use the static text only as a fallback.
        if (ctx.getDiagnosticContext().details == null) {
            if (err == namespace.EnvError.WorkingDirectoryUnavailable) {
                ctx.setDiagnosticContextFmt(profile_root, "{s}: {s}", .{ details, invocation_cwd });
            } else {
                ctx.withDiagnosticContext(diag_ctx.withDetails(details));
            }
        }

        return try command.errorResult(ctx, err, null);
    };

    // The command's own exit status becomes mere's, with nothing printed.
    namespace.exitLikeCommand(exit);
}

// Resolve profile name according to spec §15.12 precedence
fn resolveProfileName(ctx: *mere.Context, args: *const types.ParsedArgs) ![]const u8 {
    // 1. --profile/-p flag
    if (args.getString("profile")) |value| {
        return try ctx.allocator.dupe(u8, value);
    }

    // 2. Positional arg (path to profile.kdl) - independent of whether a
    // passthrough command follows the `--`.
    if (args.positional.len > 0) {
        return try buildProfileFromFile(ctx, args.positional[0]);
    }

    // 3. profile.kdl in current directory
    return buildProfile(ctx, "profile.kdl", .implicit);
}

pub fn buildProfileFromFile(ctx: *mere.Context, file_path: []const u8) ![]const u8 {
    return buildProfile(ctx, file_path, .named);
}

/// Whether the user named the profile file or mere looked for profile.kdl
/// in the current directory on its own.
const FileChoice = enum { named, implicit };

fn buildProfile(ctx: *mere.Context, file_path: []const u8, choice: FileChoice) ![]const u8 {
    const io = path.currentIo();

    // Read file once — used for both parsing and hashing. Only a profile.kdl
    // nobody asked for may be absent: that means no profile was selected.
    // Any other failure is about the file and keeps its own error, so
    // permission denied still exits as one.
    var file = path.openExistingFile(file_path) catch |err| {
        if (err == error.FileNotFound and choice == .implicit) return error.NoProfileSelected;
        return ctx.fail(err, file_path, "the profile file could not be opened");
    };
    defer file.close(io);
    const stat = file.stat(io) catch |err| return ctx.fail(err, file_path, "the profile file could not be read");
    const content = ctx.allocator.alloc(u8, @intCast(stat.size)) catch return error.OutOfMemory;
    defer ctx.allocator.free(content);
    _ = file.readPositionalAll(io, content, 0) catch |err| return ctx.fail(err, file_path, "the profile file could not be read");

    const specs = mere.generation.parseProfilePackageSpecs(ctx.allocator, content) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return ctx.fail(error.InvalidInput, file_path, "the profile file is not a valid profile.kdl");
    };
    defer {
        for (specs) |*s| @constCast(s).deinit(ctx.allocator);
        ctx.allocator.free(specs);
    }
    if (specs.len == 0) return ctx.fail(error.InvalidInput, file_path, "the profile file names no packages");
    // A file that contradicts itself is refused before any shell built
    // from it is reused.
    try mere.install.requireConsistentSpecs(ctx, specs, false);

    // Derive a deterministic profile name from file content hash
    const full_hash = mere.hash.calculateBytesHash(ctx.allocator, content) catch return error.OutOfMemory;
    defer ctx.allocator.free(full_hash);
    const profile_name = try ctx.allocator.print("shell-{s}", .{full_hash[0..12]});
    errdefer ctx.allocator.free(profile_name);

    const profile_dir = try std.fs.path.join(ctx.allocator, &.{ ctx.root_path, "mere", "profiles", profile_name });
    defer ctx.allocator.free(profile_dir);
    const store_root = try std.fs.path.join(ctx.allocator, &.{ ctx.root_path, "mere", "store" });
    defer ctx.allocator.free(store_root);
    const realized = (try mere.profile_layout.activeRealization(ctx, store_root, profile_dir)) != null;

    // An entry without a content hash tracks the repository, so a realized
    // shell is refreshed for it. A fully locked file names exact artifacts
    // and its realized shell is reused as is.
    if (realized and !hasUnlockedEntry(specs)) return profile_name;

    // The shell's stdout belongs to the command it runs: report the build
    // on stderr so `mere shell profile.kdl -- cmd` prints only what cmd
    // prints.
    ctx.routeOutputToStderr(true);
    defer ctx.routeOutputToStderr(false);

    if (!realized) {
        const segments = [_]mere.ui.Segment{
            .{ .text = "building shell profile from ", .kind = .normal },
            .{ .text = file_path, .kind = .detail },
        };
        emit.logSegmentsSeverity(ctx, .shell, .info, &segments);
        try refreshShell(ctx, specs, profile_name);
        return profile_name;
    }

    // A shell that already exists stays usable when it cannot be refreshed,
    // for example offline: say so and enter the shell built earlier.
    refreshShell(ctx, specs, profile_name) catch |err| {
        if (err == error.OutOfMemory) return err;
        // Say why, with the record the failure left (which repository,
        // which file), then drop the record: the command goes on and must
        // not report it if something later fails.
        const reason = try failureText(ctx, err);
        defer ctx.allocator.free(reason);
        ctx.resetDiagnostics();
        const segments = [_]mere.ui.Segment{
            .{ .text = "could not refresh the shell for ", .kind = .normal },
            .{ .text = file_path, .kind = .detail },
            .{ .text = ": ", .kind = .normal },
            .{ .text = reason, .kind = .detail },
            .{ .text = "; using the shell built earlier", .kind = .normal },
        };
        emit.logSegmentsSeverity(ctx, .shell, .warn, &segments);
    };

    return profile_name;
}

fn refreshShell(ctx: *mere.Context, specs: []const mere.generation.PackageSpec, profile_name: []const u8) !void {
    _ = try ctx.getConfig();
    var http_client = try mere.download.HttpTransferClient.init(ctx, command.user_agent);
    defer mere.download.HttpTransferClient.cleanupFn(ctx, http_client);
    _ = try mere.install.applyProfileSpecs(ctx, specs, http_client.client(), profile_name);
}

/// Whether any entry, requested or not, has no content hash and so tracks
/// the repository.
fn hasUnlockedEntry(specs: []const mere.generation.PackageSpec) bool {
    for (specs) |spec| {
        if (spec.content_hash == null) return true;
    }
    return false;
}

/// The failure's user-facing message with the subject and details its
/// record holds, as the command boundary leads its error line.
fn failureText(ctx: *mere.Context, err: anyerror) ![]const u8 {
    const message = mere.errors.getUserFriendlyMessage(err);
    if (ctx.diagnostic_context) |record| {
        if (record.explains(err)) return record.toErrorContext().formatWithMessage(ctx.allocator, message);
    }
    return ctx.allocator.dupe(u8, message);
}

test "a file is fully locked only when every entry, requested or not, has a content hash" {
    const locked = [_]mere.generation.PackageSpec{
        .{ .name = "busybox", .version = "1.37.0", .release = 12, .content_hash = "aaaa" },
        .{ .name = "zlib", .content_hash = "bbbb", .requested = false },
    };
    try std.testing.expect(!hasUnlockedEntry(&locked));
    const loose_dependency = [_]mere.generation.PackageSpec{
        .{ .name = "busybox", .content_hash = "aaaa" },
        .{ .name = "musl", .requested = false },
    };
    try std.testing.expect(hasUnlockedEntry(&loose_dependency));
    const pinned_version = [_]mere.generation.PackageSpec{.{ .name = "make", .version = "4.4.1", .constraint_expr = "==4.4.1" }};
    try std.testing.expect(hasUnlockedEntry(&pinned_version));
}

test "a profile file that cannot be used is reported as such, not as no profile selected" {
    const testing = std.testing;
    const io = path.currentIo();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buf);
    const root = root_buf[0..root_len];
    var ctx = mere.Context.init(testing.allocator, root);
    defer ctx.deinit();

    const missing = try std.fs.path.join(testing.allocator, &.{ root, "profile.kdl" });
    defer testing.allocator.free(missing);
    // Only the profile.kdl mere looks for on its own may be absent.
    try testing.expectError(error.NoProfileSelected, buildProfile(&ctx, missing, .implicit));
    try testing.expectError(error.FileNotFound, buildProfileFromFile(&ctx, missing));
    try expectRecordFor(&ctx, error.FileNotFound, missing, "could not be opened");

    try tmp.dir.writeFile(io, .{ .sub_path = "profile.kdl", .data = "profile {" });
    try testing.expectError(error.InvalidInput, buildProfile(&ctx, missing, .implicit));
    try expectRecordFor(&ctx, error.InvalidInput, missing, "not a valid profile.kdl");

    try tmp.dir.writeFile(io, .{ .sub_path = "profile.kdl", .data = "profile {\n}\n" });
    try testing.expectError(error.InvalidInput, buildProfile(&ctx, missing, .implicit));
    try expectRecordFor(&ctx, error.InvalidInput, missing, "names no packages");
}

fn expectRecordFor(ctx: *mere.Context, err: anyerror, subject: []const u8, details: []const u8) !void {
    const record = ctx.diagnostic_context orelse return error.TestExpectedRecord;
    try std.testing.expect(record.explains(err));
    try std.testing.expectEqualStrings(subject, record.subject.?);
    try std.testing.expect(std.mem.indexOf(u8, record.details.?, details) != null);
    ctx.resetDiagnostics();
}

/// The directory the shell enters. A named profile's active realization is
/// resolved once, on entry (§15.11); one with nothing installed gives the
/// path its single root would have, which does not exist.
pub fn resolveProfileRoot(ctx: *mere.Context, profile_name: []const u8) ![]const u8 {
    const allocator = ctx.allocator;
    const profile_dir = try std.fs.path.join(allocator, &.{ ctx.root_path, "mere", "profiles", profile_name });
    defer allocator.free(profile_dir);

    if (std.mem.eql(u8, profile_name, "system")) {
        return try std.fs.path.join(allocator, &.{ profile_dir, "current" });
    }

    const store_root = try std.fs.path.join(allocator, &.{ ctx.root_path, "mere", "store" });
    defer allocator.free(store_root);
    const active = try mere.profile_layout.activeDir(ctx, store_root, profile_dir);
    // The shell enters `current`; a change an older release made beside
    // it is not part of it until adopted (§15.3.1). Only a warning
    // depends on it, so a failure to check does not stop the shell.
    const prior_record = ctx.diagnostic_context;
    const awaiting = mere.profile_layout.awaitingAdoption(ctx, profile_dir) catch |err| blk: {
        ctx.debug("cannot check for a change awaiting adoption: {s}", .{ctx.reasonFor(err)});
        ctx.diagnostic_context = prior_record;
        break :blk false;
    };
    if (awaiting) profile_cmd.warnAwaitingAdoption(ctx, profile_name);
    if (active) |active_dir| return active_dir;
    return try std.fs.path.join(allocator, &.{ profile_dir, mere.profile_layout.ROOT_NAME });
}

pub fn createCommand(allocator: std.mem.Allocator) !*command.Command {
    const cmd = try allocator.create(command.Command);
    cmd.* = command.Command.init(allocator, shell_meta, handleShell);
    return cmd;
}
