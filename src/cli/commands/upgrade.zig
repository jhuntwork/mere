const std = @import("std");
const mere = @import("mere");
const download = mere.download;
const types = @import("../types.zig");
const payload = @import("../payload.zig");
const command = @import("../command.zig");
const sync_options = @import("../sync_options.zig");
const MereError = types.MereError;

const upgrade_meta = command.CommandMeta{
    .group = "Package Management",
    .order = 31,
    .name = "upgrade",
    .description = "Upgrade requested packages in a profile",
    .result = .change,
    .args = &[_]types.Arg{
        .{
            .name = "package",
            .description = "Requested package name(s); omit to upgrade all roots",
            .required = false,
        },
    },
    .flags = &[_]types.Flag{
        .{
            .name = "profile",
            .short = 'p',
            .description = "Profile to upgrade (default: system)",
            .flag_type = .string,
        },
        .{
            .name = "verify-store",
            .description = "Verify store content hashes during activation (slow)",
            .flag_type = .bool,
        },
        .{
            .name = "sync",
            .description = "Refresh repository metadata now, retaining verified-cache fallback",
            .flag_type = .bool,
        },
        .{
            .name = "no-sync",
            .description = "Use verified cached repository metadata without refreshing it",
            .flag_type = .bool,
        },
        .{
            .name = "dry-run",
            .short = 'n',
            .description = "Preview changes without downloading packages or changing the store, profiles, or GC roots; repository metadata follows the sync options",
            .flag_type = .bool,
        },
    },
    .examples = &[_]types.Example{
        .{ .command = "mere upgrade -n", .description = "Preview upgrading every package the system profile asks for" },
        .{ .command = "mere upgrade", .description = "Upgrade them" },
        .{ .command = "mere upgrade -p dev curl", .description = "Upgrade curl in the profile named dev" },
    },
};

pub fn handleUpgrade(ctx: *mere.Context, args: *const types.ParsedArgs) MereError!types.CommandResult {
    const package_names = args.positional;
    const profile_name = args.getString("profile") orelse "system";
    const verify_store = args.getBool("verify-store");
    const sync_policy = sync_options.repositorySyncPolicy(args) catch return MereError.InvalidInput;
    const dry_run = args.getBool("dry-run");

    ctx.withDiagnosticContext(mere.errors.DiagnosticContext.init().withSubject(
        if (package_names.len > 0) package_names[0] else profile_name,
    ));

    _ = ctx.getConfig() catch |err| return try command.errorResult(ctx, err, null);
    var http_client = download.HttpTransferClient.init(ctx, command.user_agent) catch |err| {
        return try command.errorResult(ctx, err, null);
    };
    defer download.HttpTransferClient.cleanupFn(ctx, http_client);

    const change = try payload.Change.begin(ctx, profile_name, dry_run);
    _ = mere.install.upgradePackagesFromConfig(
        ctx,
        package_names,
        http_client.client(),
        verify_store,
        sync_policy,
        profile_name,
        dry_run,
    ) catch |err| {
        change.abandon(ctx);
        return try command.errorResult(ctx, err, null);
    };

    return .{ .payload = change.finish(ctx) };
}

pub fn createCommand(allocator: std.mem.Allocator) !*command.Command {
    const cmd = try allocator.create(command.Command);
    cmd.* = command.Command.init(allocator, upgrade_meta, handleUpgrade);
    return cmd;
}
