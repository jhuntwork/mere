/// Service management CLI commands — top-level verbs that delegate to the active provider.
const std = @import("std");
const mere = @import("mere");
const types = @import("../types.zig");
const command = @import("../command.zig");
const MereError = mere.errors.MereError;
const ui = mere.ui;
const emit = ui.emit;
const services = mere.services;

// ── Command metadata ──────────────────────────────────────────────

const start_meta = command.CommandMeta{
    .group = "Service Management",
    .order = 142,
    .name = "start",
    .description = "Bring a service up now",
    .args = &[_]types.Arg{.{ .name = "name", .description = "Service name" }},
};

const stop_meta = command.CommandMeta{
    .group = "Service Management",
    .order = 143,
    .name = "stop",
    .description = "Bring a service down now",
    .args = &[_]types.Arg{.{ .name = "name", .description = "Service name" }},
};

const restart_meta = command.CommandMeta{
    .group = "Service Management",
    .order = 144,
    .name = "restart",
    .description = "Stop and start a service",
    .args = &[_]types.Arg{.{ .name = "name", .description = "Service name" }},
};

const enable_meta = command.CommandMeta{
    .group = "Service Management",
    .order = 140,
    .name = "enable",
    .description = "Add a service to the boot set",
    .args = &[_]types.Arg{.{ .name = "name", .description = "Service name" }},
};

const disable_meta = command.CommandMeta{
    .group = "Service Management",
    .order = 141,
    .name = "disable",
    .description = "Remove a service from the boot set",
    .args = &[_]types.Arg{.{ .name = "name", .description = "Service name" }},
};

const reload_meta = command.CommandMeta{
    .group = "Service Management",
    .order = 145,
    .name = "reload",
    .description = "Signal a service to reload its configuration",
    .args = &[_]types.Arg{.{ .name = "name", .description = "Service name" }},
};

const status_meta = command.CommandMeta{
    .group = "Service Management",
    .order = 146,
    .name = "status",
    .description = "Show service status (all services, or detail for one)",
    .args = &[_]types.Arg{.{ .name = "name", .description = "Service name (optional)", .required = false }},
    .result = .service_status,
};

const logs_meta = command.CommandMeta{
    .group = "Service Management",
    .order = 148,
    .name = "logs",
    .description = "Show service logs",
    .args = &[_]types.Arg{.{ .name = "name", .description = "Service name" }},
};

// ── Handlers ──────────────────────────────────────────────────────

fn requireName(args: *const types.ParsedArgs) MereError![]const u8 {
    if (args.positional.len > 0) return args.positional[0];
    return MereError.MissingArgument;
}

fn handleStart(ctx: *mere.Context, args: *const types.ParsedArgs) MereError!types.CommandResult {
    const name = try requireName(args);
    services.start(ctx, name) catch |err|
        return serviceFailure(ctx, err, "failed to start service");
    emit.resultLine(ctx, .service, name);
    return .{ .success = true, .message = "started" };
}

fn handleStop(ctx: *mere.Context, args: *const types.ParsedArgs) MereError!types.CommandResult {
    const name = try requireName(args);
    services.stop(ctx, name) catch |err|
        return serviceFailure(ctx, err, "failed to stop service");
    emit.resultLine(ctx, .service, name);
    return .{ .success = true, .message = "stopped" };
}

fn handleRestart(ctx: *mere.Context, args: *const types.ParsedArgs) MereError!types.CommandResult {
    const name = try requireName(args);
    services.restart(ctx, name) catch |err|
        return serviceFailure(ctx, err, "failed to restart service");
    emit.resultLine(ctx, .service, name);
    return .{ .success = true, .message = "restarted" };
}

fn handleEnable(ctx: *mere.Context, args: *const types.ParsedArgs) MereError!types.CommandResult {
    const name = try requireName(args);
    services.enable(ctx, name) catch |err|
        return serviceFailure(ctx, err, "failed to enable service");
    emit.resultLine(ctx, .service, name);
    return .{ .success = true, .message = "enabled" };
}

fn handleDisable(ctx: *mere.Context, args: *const types.ParsedArgs) MereError!types.CommandResult {
    const name = try requireName(args);
    services.disable(ctx, name) catch |err|
        return serviceFailure(ctx, err, "failed to disable service");
    emit.resultLine(ctx, .service, name);
    return .{ .success = true, .message = "disabled" };
}

fn handleReload(ctx: *mere.Context, args: *const types.ParsedArgs) MereError!types.CommandResult {
    const name = try requireName(args);
    services.reload(ctx, name) catch |err|
        return serviceFailure(ctx, err, "failed to reload service");
    emit.resultLine(ctx, .service, name);
    return .{ .success = true, .message = "reloaded" };
}

fn handleStatus(ctx: *mere.Context, args: *const types.ParsedArgs) MereError!types.CommandResult {
    if (args.positional.len == 0) {
        const entries = services.list(ctx) catch |err|
            return serviceFailure(ctx, err, "failed to scan service sources");
        return .{ .success = true, .payload = .{ .service_status = .{ .list = entries } } };
    }
    var detail = services.status(ctx, args.positional[0]) catch |err|
        return serviceFailure(ctx, err, "failed to read service status");
    errdefer detail.deinit(ctx.allocator);
    // The detail borrows the name from the arguments; the payload outlives them.
    detail.name = try ctx.allocator.dupe(u8, detail.name);
    return .{ .success = true, .payload = .{ .service_status = .{ .detail = detail } } };
}

fn handleLogs(ctx: *mere.Context, args: *const types.ParsedArgs) MereError!types.CommandResult {
    const name = try requireName(args);
    const sio = mere.path.currentIo();

    const output = services.readLogs(ctx, name) catch |err| switch (err) {
        error.NoLogDirectory => return try command.errorResult(ctx, err, "no log directory for service"),
        error.NoLogFile => return try command.errorResult(ctx, err, "no log file for service"),
        else => return serviceFailure(ctx, err, "failed to read logs"),
    };
    defer ctx.allocator.free(output);

    if (output.len == 0)
        return .{ .success = true, .message = "log is empty" };

    const stdout = std.Io.File.stdout();
    var buf: [4096]u8 = undefined;
    var writer = stdout.writerStreaming(sio, &buf);
    return writeLog(&writer.interface, output);
}

/// Write a service's log as it is. The log is the command's result, so one
/// that cannot be written fails the command.
pub fn writeLog(out: *std.Io.Writer, log: []const u8) types.CommandResult {
    const unwritten: types.CommandResult = .{ .success = false, .exit_code = 1, .message = "cannot write to stdout" };
    out.writeAll(log) catch return unwritten;
    out.flush() catch return unwritten;
    return .{ .success = true };
}

fn serviceFailure(ctx: *mere.Context, err: services.ServiceError, fallback: []const u8) !types.CommandResult {
    const message = switch (err) {
        error.UnsupportedProvider => "configured init provider is not implemented for service management",
        error.InvalidConfig, error.PermissionDenied, error.OutOfMemory => null,
        else => fallback,
    };
    return command.errorResult(ctx, err, message);
}

// ── Registration ──────────────────────────────────────────────────

pub fn createCommands(allocator: std.mem.Allocator) ![8]*command.Command {
    const specs = .{
        .{ start_meta, handleStart },
        .{ stop_meta, handleStop },
        .{ restart_meta, handleRestart },
        .{ enable_meta, handleEnable },
        .{ disable_meta, handleDisable },
        .{ reload_meta, handleReload },
        .{ status_meta, handleStatus },
        .{ logs_meta, handleLogs },
    };

    var cmds: [8]*command.Command = undefined;
    inline for (specs, 0..) |spec, i| {
        cmds[i] = try allocator.create(command.Command);
        cmds[i].* = command.Command.init(allocator, spec[0], spec[1]);
    }
    return cmds;
}
