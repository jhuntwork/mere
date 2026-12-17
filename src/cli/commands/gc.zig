const std = @import("std");
const mere = @import("mere");
const types = @import("../types.zig");
const command = @import("../command.zig");
const MereError = mere.errors.MereError;
const ui = mere.ui;
const emit = ui.emit;

// Import GC module
const gc = @import("mere").gc;

/// GC command metadata
const gc_meta = command.CommandMeta{
    .name = "gc",
    .description = "Run garbage collection on the store",
    .flags = &[_]types.Flag{
        .{
            .name = "dry-run",
            .short = 'n',
            .description = "Show what would be deleted without deleting",
            .flag_type = .bool,
        },
    },
    .examples = &[_]types.Example{
        .{ .command = "mere store clean -n", .description = "List the store objects that nothing references" },
        .{ .command = "mere store clean", .description = "Remove them" },
    },
};

fn emitGCPathLine(ctx: *mere.Context, path: []const u8) void {
    const segments = [_]ui.Segment{
        .{ .text = "  ", .kind = .normal },
        .{ .text = path, .kind = .detail },
    };
    emit.resultSegments(ctx, .gc, &segments);
}

fn emitGCSummary(ctx: *mere.Context, action: []const u8, count: usize) void {
    var count_buf: [32]u8 = undefined;
    const count_text = std.mem.print(&count_buf, "{d}", .{count}) catch return;
    const segments = [_]ui.Segment{
        .{ .text = "summary: ", .kind = .normal },
        .{ .text = action, .kind = .label },
        .{ .text = " ", .kind = .normal },
        .{ .text = count_text, .kind = .detail },
        .{ .text = " path(s)", .kind = .normal },
    };
    emit.resultSegments(ctx, .gc, &segments);
}

/// GC command handler
pub fn handleGC(ctx: *mere.Context, args: *const types.ParsedArgs) MereError!types.CommandResult {
    const dry_run = args.getBool("dry-run");

    if (try command.acquireStoreLockOrResult(ctx)) |result| return result;
    defer ctx.releaseStoreLock();

    emit.phaseStart(ctx, .gc, null);
    emit.stepStartLast(ctx, .gc, "collect", true);

    var result = gc.collectGarbage(ctx, .{
        .dry_run = dry_run,
    }) catch |err| {
        const msg = switch (err) {
            gc.GCError.NoRoots => "no GC roots found - nothing is protected, refusing to run",
            gc.GCError.PermissionDenied => "permission denied",
            gc.GCError.LockFailed => "failed to acquire lock",
            else => "garbage collection failed",
        };
        emit.stepEnd(ctx, .gc, "collect", false);
        emit.phaseEnd(ctx, .gc, false);
        return try command.errorResult(ctx, err, msg);
    };
    defer result.deinit();

    // Reported separately from deleted store paths: reclaimed staging is debris
    // from interrupted installs, not an object anyone chose to keep, and its
    // random name would mean nothing to the reader.
    if (result.reclaimed_staging > 0) {
        var buf: [96]u8 = undefined;
        const text = std.mem.print(
            &buf,
            "reclaimed {d} abandoned staging director{s}",
            .{ result.reclaimed_staging, if (result.reclaimed_staging == 1) @as([]const u8, "y") else "ies" },
        ) catch "reclaimed abandoned staging directories";
        emit.resultLine(ctx, .gc, text);
    }

    if (result.converted_profiles.items.len > 0) {
        emit.resultLine(ctx, .gc, if (dry_run) "would convert to generations:" else "converted to generations:");
        for (result.converted_profiles.items) |path| emitGCPathLine(ctx, path);
    }

    if (result.deleted_paths.items.len == 0) {
        if (dry_run) {
            emit.resultLine(ctx, .gc, "nothing to delete.");
        } else {
            emit.resultLine(ctx, .gc, "no unreachable paths found.");
        }
    } else {
        if (dry_run) {
            emit.resultLine(ctx, .gc, "would delete:");
        } else {
            emit.resultLine(ctx, .gc, "deleted:");
        }

        for (result.deleted_paths.items) |path| {
            emitGCPathLine(ctx, path);
        }

        if (dry_run) {
            emitGCSummary(ctx, "would delete", result.deleted_paths.items.len);
        } else {
            emitGCSummary(ctx, "deleted", result.deleted_paths.items.len);
        }
    }

    emit.stepEnd(ctx, .gc, "collect", true);
    emit.phaseEnd(ctx, .gc, true);

    return types.CommandResult{
        .success = true,
    };
}

/// Create the GC command
pub fn createCommand(allocator: std.mem.Allocator) !*command.Command {
    const gc_cmd = try allocator.create(command.Command);
    gc_cmd.* = command.Command.init(allocator, gc_meta, handleGC);

    return gc_cmd;
}
