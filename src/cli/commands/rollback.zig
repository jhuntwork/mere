//! `mere rollback [gen]`: return a profile to an earlier generation, by
//! default the one its active generation was made from.

const std = @import("std");
const mere = @import("mere");
const types = @import("../types.zig");
const command = @import("../command.zig");
const generation_cmd = @import("generation.zig");
const MereError = types.MereError;
const rollback = mere.rollback;

pub const meta = command.CommandMeta{
    .group = "Package Management",
    .order = 56,
    .name = "rollback",
    .description = "Return a profile to an earlier generation: by default, the one its active generation was made from",
    .result = .rollback,
    .args = &[_]types.Arg{.{
        .name = "generation",
        .description = "Generation to return to (default: the one the active generation was made from, as 'mere history' shows)",
        .required = false,
    }},
    .flags = &[_]types.Flag{
        .{
            .name = "profile",
            .short = 'p',
            .description = "Profile to roll back (default: system)",
            .flag_type = .string,
        },
        .{
            .name = "dry-run",
            .short = 'n',
            .description = "Show the generation and package changes without activating anything",
            .flag_type = .bool,
        },
        .{
            .name = "verify-store",
            .description = "Verify store content hashes during activation (slow)",
            .flag_type = .bool,
        },
    },
    .examples = &[_]types.Example{
        .{ .command = "mere rollback -n", .description = "Preview undoing the last change to the system profile" },
        .{ .command = "mere rollback", .description = "Undo it" },
        .{ .command = "mere rollback -p dev 3", .description = "Return the profile named dev to generation 3" },
    },
};

pub fn handleRollback(ctx: *mere.Context, args: *const types.ParsedArgs) MereError!types.CommandResult {
    const requested: ?u32 = if (args.positional.len > 0)
        std.fmt.parseInt(u32, args.positional[0], 10) catch
            return try command.errorResult(ctx, ctx.fail(error.InvalidInput, args.positional[0], "not a generation number"), null)
    else
        null;
    const dry_run = args.getBool("dry-run");
    const verify_store = args.getBool("verify-store");

    const name = args.getString("profile") orelse "system";
    const system = std.mem.eql(u8, name, "system");
    const profile_dir = if (system)
        std.fs.path.join(ctx.allocator, &.{ ctx.root_path, "mere", "profiles", "system" }) catch return MereError.OutOfMemory
    else switch (try generation_cmd.namedProfileDir(ctx, name)) {
        .dir => |dir| dir,
        .refused => |result| return result,
    };
    defer ctx.allocator.free(profile_dir);
    const store_root = std.fs.path.join(ctx.allocator, &.{ ctx.root_path, "mere", "store" }) catch return MereError.OutOfMemory;
    defer ctx.allocator.free(store_root);

    if (!dry_run) {
        // System activation uses the selected init provider, as install does.
        if (system) _ = ctx.getConfig() catch |err| return try command.errorResult(ctx, err, "failed to load configuration");
        if (try command.acquireStoreLockOrResult(ctx)) |result| return result;
    }
    defer if (!dry_run) ctx.releaseStoreLock();

    const plan = switch (try planFor(ctx, store_root, profile_dir, system, requested)) {
        .plan => |plan| plan,
        .failed => |result| return result,
    };
    errdefer plan.destroy(ctx.allocator);
    plan.profile = try plan.arena.allocator().dupe(u8, name);
    if (dry_run) plan.dry_run = true;

    if (!plan.dry_run and plan.from != plan.to) {
        if (system) {
            const result = switch (try generation_cmd.activateSystemLocked(ctx, plan.to, verify_store)) {
                .done => |done| done,
                .failed => |failure| {
                    plan.destroy(ctx.allocator);
                    return failure;
                },
            };
            plan.system = .{
                .etc_copied = result.etc_copied,
                .etc_unchanged = result.etc_skipped,
                .etc_differing = result.etc_differing,
                .boot_artifacts_staged = result.boot_artifacts_staged,
            };
        } else switch (try generation_cmd.activateNamedLocked(ctx, profile_dir, plan.to, verify_store)) {
            .done => {},
            .failed => |failure| {
                plan.destroy(ctx.allocator);
                return failure;
            },
        }
    }
    return .{ .success = true, .payload = .{ .rollback = plan } };
}

/// Work out the rollback, or the failure result that refuses it.
fn planFor(ctx: *mere.Context, store_root: []const u8, profile_dir: []const u8, system: bool, requested: ?u32) MereError!union(enum) { plan: *rollback.Plan, failed: types.CommandResult } {
    const io = mere.path.currentIo();
    // Opened as `history` opens it: the system profile as its own commands
    // do, a named one without following a link (§15.3.1).
    const opened = if (system)
        std.Io.Dir.openDirAbsolute(io, profile_dir, .{ .iterate = true })
    else
        mere.profile_layout.openProfile(profile_dir);
    var dir = opened catch |err| {
        const failure = switch (err) {
            error.FileNotFound => if (system)
                ctx.fail(error.NoActiveGeneration, profile_dir, "the system profile has no generations yet")
            else
                ctx.fail(error.ProfileNotFound, profile_dir, null),
            error.AccessDenied, error.PermissionDenied => ctx.fail(error.PermissionDenied, profile_dir, "failed to open profile directory"),
            else => ctx.failFmt(error.FileSystem, profile_dir, "failed to open profile directory: {s}", .{@errorName(err)}),
        };
        return .{ .failed = try command.errorResult(ctx, failure, null) };
    };
    defer dir.close(io);

    const kind: mere.history.ProfileKind = if (system) .system else .named;
    const outcome = rollback.planIn(ctx.allocator, store_root, dir, kind, requested) catch |err|
        return .{ .failed = try command.errorResult(ctx, ctx.fail(err, profile_dir, "failed to read the profile's generations"), null) };
    return switch (outcome) {
        .plan => |plan| .{ .plan = plan },
        .refused => |refusal| .{ .failed = try command.errorResult(ctx, refuse(ctx, profile_dir, refusal), null) },
    };
}

fn refuse(ctx: *mere.Context, profile_dir: []const u8, refusal: rollback.Refusal) anyerror {
    return switch (refusal.reason) {
        .no_active => if (refusal.detail) |detail|
            ctx.failFmt(error.NoActiveGeneration, profile_dir, "no generation is active: {s}", .{detail})
        else
            ctx.fail(error.NoActiveGeneration, profile_dir, "no generation is active"),
        .no_earlier => ctx.fail(error.NoEarlierGeneration, profile_dir, refusal.detail),
        .not_found => if (refusal.detail) |detail|
            ctx.failFmt(error.GenerationNotFound, profile_dir, "gen-{d} cannot be used: {s}", .{ refusal.generation, detail })
        else
            ctx.failFmt(error.GenerationNotFound, profile_dir, "gen-{d} does not exist", .{refusal.generation}),
    };
}

pub fn createCommand(allocator: std.mem.Allocator) !*command.Command {
    const cmd = try allocator.create(command.Command);
    cmd.* = command.Command.init(allocator, meta, handleRollback);
    return cmd;
}
