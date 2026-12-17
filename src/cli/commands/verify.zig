const std = @import("std");
const mere = @import("mere");
const types = @import("../types.zig");
const command = @import("../command.zig");
const MereError = mere.errors.MereError;
const ui = mere.ui;
const emit = ui.emit;

const verify_mod = mere.verify;

const verify_meta = command.CommandMeta{
    .name = "verify",
    .description = "Verify store, profiles, and GC roots",
    .flags = &[_]types.Flag{
        .{
            .name = "store",
            .description = "Verify store objects",
            .flag_type = .bool,
        },
        .{
            .name = "profiles",
            .description = "Verify profile generations",
            .flag_type = .bool,
        },
        .{
            .name = "gc-roots",
            .description = "Verify GC roots",
            .flag_type = .bool,
        },
        .{
            .name = "profile",
            .short = 'p',
            .description = "Profile to verify (default: all)",
            .flag_type = .string,
        },
        .{
            .name = "runtime",
            .description = "Verify profiles, and check that their dynamic executables find every symbol they need (advisory)",
            .flag_type = .bool,
        },
        .{
            .name = "full",
            .description = "Recompute content hashes (slow)",
            .flag_type = .bool,
        },
    },
    .result = .verification,
    .examples = &[_]types.Example{
        .{ .command = "mere store verify", .description = "Check the store, the profiles and the GC roots" },
        .{ .command = "mere store verify --full", .description = "Also recompute every store object's content hash (slow)" },
        .{ .command = "mere store verify --runtime -p system", .description = "Check the system profile's generations, and whether their executables would find every symbol they need" },
    },
};

pub fn handleVerify(ctx: *mere.Context, args: *const types.ParsedArgs) MereError!types.CommandResult {
    const verify_store = args.getBool("store");
    const verify_profiles = args.getBool("profiles") or args.getBool("runtime");
    const verify_gc_roots = args.getBool("gc-roots");

    var opts = verify_mod.VerifyOptions{
        .verify_store = verify_store,
        .verify_profiles = verify_profiles,
        .verify_gc_roots = verify_gc_roots,
        .runtime = args.getBool("runtime"),
        .full_hash = args.getBool("full"),
        .profile = args.getString("profile"),
    };

    if (!verify_store and !verify_profiles and !verify_gc_roots) {
        opts.verify_store = true;
        opts.verify_profiles = true;
        opts.verify_gc_roots = true;
    }

    emit.phaseStart(ctx, .verify, null);
    const step_count: u8 =
        @as(u8, @intFromBool(opts.verify_store)) +
        @as(u8, @intFromBool(opts.verify_profiles)) +
        @as(u8, @intFromBool(opts.verify_gc_roots));
    var step_index: u8 = 0;
    if (opts.verify_store) {
        step_index += 1;
        emit.stepStartLast(ctx, .verify, "store", step_index == step_count);
    }
    if (opts.verify_profiles) {
        step_index += 1;
        emit.stepStartLast(ctx, .verify, "profiles", step_index == step_count);
    }
    if (opts.verify_gc_roots) {
        step_index += 1;
        emit.stepStartLast(ctx, .verify, "gc-roots", step_index == step_count);
    }

    const report = verify_mod.verifyAll(ctx, opts) catch |err| {
        emit.phaseEnd(ctx, .verify, false);
        const message = switch (err) {
            verify_mod.VerifyError.PermissionDenied => "permission denied",
            verify_mod.VerifyError.FileSystem => "filesystem error",
            verify_mod.VerifyError.InvalidInput => "invalid input",
            verify_mod.VerifyError.OutOfMemory => "out of memory",
        };
        return try command.errorResult(ctx, err, message);
    };

    const success = report.issues.items.len == 0;
    if (opts.verify_store) emit.stepEnd(ctx, .verify, "store", report.store_issues == 0);
    if (opts.verify_profiles) emit.stepEnd(ctx, .verify, "profiles", report.profile_issues == 0);
    if (opts.verify_gc_roots) emit.stepEnd(ctx, .verify, "gc-roots", report.gc_roots_issues == 0);
    emit.phaseEnd(ctx, .verify, success);

    // The summary and the issues are the report the command was asked for,
    // so they are its result whether or not issues were found; issues also
    // make it a failure.
    return .{
        .success = success,
        .exit_code = if (success) 0 else 1,
        .failure = if (success) null else .{ .code = .failed, .summary = "verification found issues" },
        .payload = .{ .verification = .{
            .report = report,
            .store = opts.verify_store,
            .profiles = opts.verify_profiles,
            .gc_roots = opts.verify_gc_roots,
        } },
    };
}

pub fn createCommand(allocator: std.mem.Allocator) !*command.Command {
    const cmd = try allocator.create(command.Command);
    cmd.* = command.Command.init(allocator, verify_meta, handleVerify);
    return cmd;
}
