const std = @import("std");
const mere = @import("mere");
const download = mere.download;
const types = @import("../types.zig");
const payload = @import("../payload.zig");
const command = @import("../command.zig");
const sync_options = @import("../sync_options.zig");
const MereError = types.MereError;

/// Install command metadata
const install_meta = command.CommandMeta{
    .group = "Package Management",
    .order = 30,
    .name = "install",
    .description = "Install one or more packages and all dependencies",
    .result = .change,
    .args = &[_]types.Arg{
        .{
            .name = "package",
            .description = "Package name(s) to install",
            .required = true,
        },
    },
    .flags = &[_]types.Flag{
        .{
            .name = "profile",
            .short = 'p',
            .description = "Profile to install to (default: system)",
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
        .{ .command = "mere install -n jq", .description = "Preview installing jq and its dependencies" },
        .{ .command = "mere install jq", .description = "Install jq into the system profile" },
        .{ .command = "mere install -p dev busybox curl", .description = "Install busybox and curl into the profile named dev" },
    },
};

/// Install command handler
pub fn handleInstall(ctx: *mere.Context, args: *const types.ParsedArgs) MereError!types.CommandResult {
    if (args.positional.len == 0) {
        return MereError.MissingArgument;
    }

    const package_names = args.positional;
    const profile_name = args.getString("profile") orelse "system";
    const verify_store = args.getBool("verify-store");
    const sync_policy = sync_options.repositorySyncPolicy(args) catch return MereError.InvalidInput;
    const dry_run = args.getBool("dry-run");

    // Set initial diagnostic context - the subject is the package being installed
    const diagnostic_ctx = mere.errors.DiagnosticContext.init()
        .withSubject(package_names[0]);
    ctx.withDiagnosticContext(diagnostic_ctx);

    const change = try payload.Change.begin(ctx, profile_name, dry_run);

    // Error boundary: catch all errors and map them to user-friendly messages at CLI boundary
    // Whether activation was deferred is recorded in the change.
    _ = performInstallation(ctx, package_names, profile_name, verify_store, sync_policy, dry_run) catch |err| {
        change.abandon(ctx);
        return try command.errorResult(ctx, err, null);
    };
    return .{ .payload = change.finish(ctx) };
}

/// Perform the actual installation logic without error logging
/// All errors are propagated to the CLI boundary for single-point logging
fn performInstallation(
    ctx: *mere.Context,
    package_names: []const []const u8,
    profile_name: []const u8,
    verify_store: bool,
    sync_policy: mere.repo_sync.SyncPolicy,
    dry_run: bool,
) !mere.install.InstallCommandOutcome {
    // Ensure configuration is loaded (no logging - errors propagate)
    _ = try ctx.getConfig();

    // Create curl-backed TransferClient (no logging - errors propagate)
    var http_client = try download.HttpTransferClient.init(ctx, command.user_agent);
    defer download.HttpTransferClient.cleanupFn(ctx, http_client);
    const client = http_client.client();

    // Perform installation (no logging - errors propagate)
    return try mere.install.installPackagesFromConfig(ctx, package_names, client, profile_name, .{
        .verify_store = verify_store,
        .sync_policy = sync_policy,
        .dry_run = dry_run,
    });
}

/// Create the install command
pub fn createCommand(allocator: std.mem.Allocator) !*command.Command {
    const cmd = try allocator.create(command.Command);
    cmd.* = command.Command.init(allocator, install_meta, handleInstall);
    return cmd;
}
