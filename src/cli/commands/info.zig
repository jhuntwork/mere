//! `mere info`: what is known about one package.

const std = @import("std");
const mere = @import("mere");
const download = mere.download;
const types = @import("../types.zig");
const command = @import("../command.zig");
const sync_options = @import("../sync_options.zig");
const MereError = types.MereError;

const info_meta = command.CommandMeta{
    .group = "Package Management",
    .order = 25,
    .name = "info",
    .description = "Show a package: its newest version, description, what it needs and provides, and whether it is installed",
    .result = .info,
    .args = &[_]types.Arg{
        .{ .name = "package", .description = "Package name", .required = true },
    },
    .flags = &[_]types.Flag{
        .{
            .name = "profile",
            .short = 'p',
            .description = "Profile to look in for an installed copy (default: system)",
            .flag_type = .string,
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
        .{ .command = "mere info curl", .description = "Describe curl and whether the system profile has it" },
        .{ .command = "mere info -p dev curl", .description = "The same for the profile named dev" },
        .{ .command = "mere --json info curl", .description = "The same, as a JSON document" },
    },
};

pub fn handleInfo(ctx: *mere.Context, args: *const types.ParsedArgs) MereError!types.CommandResult {
    if (args.positional.len == 0) return MereError.MissingArgument;
    const name = args.positional[0];
    const named_profile = args.getString("profile");
    const sync_policy = try sync_options.repositorySyncPolicy(ctx, args);

    var http_client = try download.HttpTransferClient.init(ctx, command.user_agent);
    defer download.HttpTransferClient.cleanupFn(ctx, http_client);

    const info = mere.package_info.lookup(ctx, name, http_client.client(), .{
        .profile = named_profile orelse "system",
        .profile_named = named_profile != null,
        .sync_policy = sync_policy,
    }) catch |err| return try command.errorResult(ctx, err, null);
    return .{ .success = true, .payload = .{ .info = info } };
}

pub fn createCommand(allocator: std.mem.Allocator) !*command.Command {
    const cmd = try allocator.create(command.Command);
    cmd.* = command.Command.init(allocator, info_meta, handleInfo);
    return cmd;
}
