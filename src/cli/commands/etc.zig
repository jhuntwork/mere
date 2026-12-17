const std = @import("std");
const mere = @import("mere");
const types = @import("../types.zig");
const command = @import("../command.zig");
const MereError = mere.errors.MereError;
const path = mere.path;

// Import etc module
const etc = @import("mere").etc;

fn collectUnifiedDiff(ctx: *mere.Context, left_path: []const u8, right_path: []const u8) !struct {
    identical: bool,
    output: []u8,
    stderr: []u8,
} {
    const argv = [_][]const u8{ "diff", "-u", left_path, right_path };
    const result = try std.process.run(ctx.allocator, path.currentIo(), .{
        .argv = &argv,
    });
    errdefer {
        ctx.allocator.free(result.stdout);
        ctx.allocator.free(result.stderr);
    }

    return switch (result.term) {
        .exited => |code| switch (code) {
            0 => .{ .identical = true, .output = result.stdout, .stderr = result.stderr },
            1 => .{ .identical = false, .output = result.stdout, .stderr = result.stderr },
            else => {
                ctx.allocator.free(result.stdout);
                ctx.allocator.free(result.stderr);
                return MereError.FileSystem;
            },
        },
        else => {
            ctx.allocator.free(result.stdout);
            ctx.allocator.free(result.stderr);
            return MereError.FileSystem;
        },
    };
}

/// Etc command metadata
const etc_meta = command.CommandMeta{
    .group = "Package Management",
    .order = 80,
    .name = "etc",
    .description = "Manage /etc configuration files",
};

fn etcPathResult(
    ctx: *mere.Context,
    action: []const u8,
    path_text: []const u8,
    backup_path: ?[]const u8,
) !types.CommandResult {
    if (backup_path) |backup| {
        const segments = [_]mere.ui.Segment{
            .{ .text = "active default ", .kind = .normal },
            .{ .text = action, .kind = .success },
            .{ .text = ": ", .kind = .normal },
            .{ .text = path_text, .kind = .detail },
            .{ .text = " (backup at ", .kind = .normal },
            .{ .text = backup, .kind = .detail },
            .{ .text = ")", .kind = .normal },
        };
        return types.CommandResult.createSuccessSegments(ctx.allocator, &segments);
    }

    const segments = [_]mere.ui.Segment{
        .{ .text = "active default ", .kind = .normal },
        .{ .text = action, .kind = .success },
        .{ .text = ": ", .kind = .normal },
        .{ .text = path_text, .kind = .detail },
    };
    return types.CommandResult.createSuccessSegments(ctx.allocator, &segments);
}

/// Status subcommand metadata
const status_meta = command.CommandMeta{
    .name = "status",
    .description = "Show /etc drift relative to the active system generation",
    .result = .etc_status,
    .examples = &[_]types.Example{
        .{ .command = "mere etc status", .description = "List the /etc files the system generation provides defaults for, and which differ" },
    },
};

/// Diff subcommand metadata
const diff_meta = command.CommandMeta{
    .name = "diff",
    .description = "Show diff between /etc and the active system default",
    .result = .etc_diff,
    .args = &[_]types.Arg{
        .{
            .name = "path",
            .description = "Path under /etc managed by the active system generation",
            .required = true,
        },
    },
    .examples = &[_]types.Example{
        .{ .command = "mere etc diff /etc/hosts", .description = "Show how /etc/hosts differs from its default" },
    },
};

/// Apply subcommand metadata
const apply_meta = command.CommandMeta{
    .name = "apply",
    .description = "Replace /etc with the active system default (backs up to .old)",
    .args = &[_]types.Arg{
        .{
            .name = "path",
            .description = "Path under /etc managed by the active system generation",
            .required = true,
        },
    },
    .examples = &[_]types.Example{
        .{ .command = "mere etc apply /etc/hosts", .description = "Replace /etc/hosts with its default, keeping the old file as /etc/hosts.old; 'mere etc diff /etc/hosts' shows the difference first" },
    },
};

/// Main etc command handler
fn handleEtc(ctx: *mere.Context, args: *const types.ParsedArgs) MereError!types.CommandResult {
    _ = ctx;
    _ = args;
    return types.CommandResult{ .success = true };
}

/// Status handler - inspect live /etc drift against active defaults
pub fn handleStatus(ctx: *mere.Context, args: *const types.ParsedArgs) MereError!types.CommandResult {
    _ = args;

    const status = etc.collectActiveStatus(ctx) catch |err| {
        return mapActiveStatusError(ctx, err);
    };
    return .{ .success = true, .payload = .{ .etc_status = status } };
}

/// Diff handler - show diff between current /etc content and the active default
pub fn handleDiff(ctx: *mere.Context, args: *const types.ParsedArgs) MereError!types.CommandResult {
    if (args.positional.len < 1) {
        return MereError.MissingArgument;
    }

    var lookup = etc.lookupActiveTemplate(ctx, args.positional[0]) catch |err| {
        return mapActiveLookupError(ctx, args.positional[0], err);
    };
    const entry = lookup.entry();

    // Only two regular files, or a default file that is missing from /etc,
    // have a text diff, and only people get it: the --json result gives
    // both paths instead.
    if (args.getBool("json") or entry.state == .identical or
        entry.source_link != null or (entry.live_kind != null and entry.live_kind.? != .file))
    {
        return .{ .success = true, .payload = .{ .etc_diff = .{ .lookup = lookup, .diff = null } } };
    }

    const left_path = if (entry.state == .missing) "/dev/null" else entry.etc_path;
    const diff_result = collectUnifiedDiff(ctx, left_path, entry.source_path) catch |err| {
        lookup.deinit();
        return try command.errorResult(ctx, err, "failed to run diff -u");
    };
    ctx.allocator.free(diff_result.stderr);
    if (diff_result.identical) {
        ctx.allocator.free(diff_result.output);
        return .{ .success = true, .payload = .{ .etc_diff = .{ .lookup = lookup, .diff = null } } };
    }
    return .{ .success = true, .payload = .{ .etc_diff = .{ .lookup = lookup, .diff = diff_result.output } } };
}

/// Apply handler - replace current /etc content with the active default
pub fn handleApply(ctx: *mere.Context, args: *const types.ParsedArgs) MereError!types.CommandResult {
    if (args.positional.len < 1) {
        return MereError.MissingArgument;
    }

    var lookup = etc.lookupActiveTemplate(ctx, args.positional[0]) catch |err| {
        return mapActiveLookupError(ctx, args.positional[0], err);
    };
    defer lookup.deinit();
    const entry = lookup.entry();

    if (entry.state == .identical) {
        const segments = [_]mere.ui.Segment{
            .{ .text = "active default already matches: ", .kind = .normal },
            .{ .text = entry.etc_path, .kind = .detail },
        };
        return types.CommandResult.createSuccessSegments(ctx.allocator, &segments);
    }

    etc.applyTemplate(ctx, entry) catch |err| {
        return mapEtcCommandError(ctx, err, "failed to apply active system default");
    };

    if (entry.state == .missing) {
        return etcPathResult(ctx, "installed", entry.etc_path, null);
    }

    const backup_path = try ctx.allocator.print("{s}.old", .{entry.etc_path});
    return etcPathResult(ctx, "applied", entry.etc_path, backup_path);
}

fn mapEtcCommandError(ctx: *mere.Context, err: etc.EtcError, default_msg: []const u8) !types.CommandResult {
    const msg = switch (err) {
        etc.EtcError.DuplicateTemplate => "duplicate /etc template in active system generation",
        etc.EtcError.PermissionDenied => "permission denied",
        else => default_msg,
    };
    return command.errorResult(ctx, err, msg);
}

fn mapActiveStatusError(ctx: *mere.Context, err: etc.ActiveStatusError) !types.CommandResult {
    const message: ?[]const u8 = switch (err) {
        error.NoActiveGeneration => "system profile has no active generation",
        error.OutOfMemory => "out of memory while loading active system generation",
        error.DuplicateTemplate => "duplicate /etc template in active system generation",
        error.PermissionDenied => "permission denied",
        else => "failed to inspect /etc state",
    };
    return command.errorResult(ctx, err, message);
}

fn mapActiveLookupError(ctx: *mere.Context, raw_path: []const u8, err: etc.ActiveLookupError) !types.CommandResult {
    if (err == error.TemplateNotFound) {
        ctx.withDiagnosticContext(mere.errors.DiagnosticContext.init().withSubject(raw_path));
        return command.errorResult(ctx, MereError.InvalidInput, "no active system default found");
    }
    return mapActiveStatusError(ctx, switch (err) {
        error.NoActiveGeneration => error.NoActiveGeneration,
        error.OutOfMemory => error.OutOfMemory,
        error.PermissionDenied => error.PermissionDenied,
        error.DuplicateTemplate => error.DuplicateTemplate,
        else => error.FileSystem,
    });
}

/// Create the etc command with its subcommands
pub fn createCommand(allocator: std.mem.Allocator) !*command.Command {
    const etc_cmd = try allocator.create(command.Command);
    etc_cmd.* = command.Command.init(allocator, etc_meta, handleEtc);

    const status_cmd = try allocator.create(command.Command);
    status_cmd.* = command.Command.init(allocator, status_meta, handleStatus);

    const diff_cmd = try allocator.create(command.Command);
    diff_cmd.* = command.Command.init(allocator, diff_meta, handleDiff);

    const apply_cmd = try allocator.create(command.Command);
    apply_cmd.* = command.Command.init(allocator, apply_meta, handleApply);

    try etc_cmd.addSubcommand(status_cmd);
    try etc_cmd.addSubcommand(diff_cmd);
    try etc_cmd.addSubcommand(apply_cmd);

    return etc_cmd;
}
