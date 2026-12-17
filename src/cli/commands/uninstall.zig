const std = @import("std");
const mere = @import("mere");
const download = mere.download;
const types = @import("../types.zig");
const payload = @import("../payload.zig");
const command = @import("../command.zig");
const sync_options = @import("../sync_options.zig");
const MereError = types.MereError;

const uninstall_meta = command.CommandMeta{
    .group = "Package Management",
    .order = 40,
    .name = "uninstall",
    .description = "Uninstall one or more packages from a profile",
    .result = .change,
    .args = &[_]types.Arg{
        .{
            .name = "package",
            .description = "Package name(s) to uninstall",
            .required = true,
        },
    },
    .flags = &[_]types.Flag{
        .{
            .name = "profile",
            .short = 'p',
            .description = "Profile to uninstall from (default: system)",
            .flag_type = .string,
        },
        .{
            .name = "cascade",
            .description = "Also remove packages that depend on the uninstalled package",
            .flag_type = .bool,
        },
        .{
            .name = "dry-run",
            .short = 'n',
            .description = "Preview removals without changing the store, profiles, or GC roots; repository metadata follows the sync options",
            .flag_type = .bool,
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
    },
    .examples = &[_]types.Example{
        .{ .command = "mere uninstall -n curl", .description = "Preview removing curl from the system profile" },
        .{ .command = "mere uninstall curl", .description = "Remove it" },
        .{ .command = "mere uninstall -n -p dev --cascade zlib-ng", .description = "Preview removing zlib-ng and the packages that depend on it from the profile named dev" },
    },
};

pub fn handleUninstall(ctx: *mere.Context, args: *const types.ParsedArgs) MereError!types.CommandResult {
    if (args.positional.len == 0) {
        return MereError.MissingArgument;
    }

    const package_names = args.positional;
    const profile_name = args.getString("profile") orelse "system";
    const verify_store = args.getBool("verify-store");
    const sync_policy = sync_options.repositorySyncPolicy(args) catch return MereError.InvalidInput;
    const cascade = args.getBool("cascade");
    const dry_run = args.getBool("dry-run");

    const diagnostic_ctx = mere.errors.DiagnosticContext.init()
        .withSubject(package_names[0]);
    ctx.withDiagnosticContext(diagnostic_ctx);

    const change = try payload.Change.begin(ctx, profile_name, dry_run);
    const result = performUninstall(ctx, package_names, profile_name, verify_store, sync_policy, cascade, dry_run) catch |err| {
        change.abandon(ctx);
        return try command.errorResult(ctx, err, null);
    };

    if (result) |msg| {
        change.abandon(ctx);
        return types.CommandResult{
            .success = false,
            .exit_code = 1,
            .message = msg,
        };
    }

    return .{ .payload = change.finish(ctx) };
}

fn performUninstall(
    ctx: *mere.Context,
    package_names: []const []const u8,
    profile_name: []const u8,
    verify_store: bool,
    sync_policy: mere.repo_sync.SyncPolicy,
    cascade: bool,
    dry_run: bool,
) !?[]const u8 {
    _ = try ctx.getConfig();

    var http_client = try download.HttpTransferClient.init(ctx, command.user_agent);
    defer download.HttpTransferClient.cleanupFn(ctx, http_client);
    const client = http_client.client();

    return try mere.install.uninstallPackagesFromConfig(
        ctx,
        package_names,
        client,
        verify_store,
        sync_policy,
        profile_name,
        cascade,
        dry_run,
    );
}

pub fn createCommand(allocator: std.mem.Allocator) !*command.Command {
    const cmd = try allocator.create(command.Command);
    cmd.* = command.Command.init(allocator, uninstall_meta, handleUninstall);
    return cmd;
}
