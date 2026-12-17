const std = @import("std");
const mere = @import("mere");
const types = @import("../types.zig");
const command = @import("../command.zig");
const sync_options = @import("../sync_options.zig");
const MereError = mere.errors.MereError;

const search_meta = command.CommandMeta{
    .group = "Package Management",
    .order = 20,
    .name = "search",
    .description = "Search for packages by name across all configured repositories",
    .result = .search_hits,
    .args = &[_]types.Arg{
        .{
            .name = "term",
            .description = "Search term (substring match on package name)",
            .required = true,
        },
    },
    .flags = &[_]types.Flag{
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
        .{ .command = "mere search python", .description = "Find packages whose name contains python" },
        .{ .command = "mere search --no-sync python", .description = "The same, from cached repository metadata without refreshing it" },
        .{ .command = "mere --json search python", .description = "The same, as a JSON document" },
    },
};

pub fn handleSearch(ctx: *mere.Context, args: *const types.ParsedArgs) MereError!types.CommandResult {
    if (args.positional.len < 1) {
        return MereError.MissingArgument;
    }

    const term = args.positional[0];
    ctx.withDiagnosticContext(mere.errors.DiagnosticContext.init().withSubject(term));
    const sync_policy = sync_options.repositorySyncPolicy(args) catch return MereError.InvalidInput;

    var http_client = try mere.download.HttpTransferClient.init(ctx, command.user_agent);
    defer mere.download.HttpTransferClient.cleanupFn(ctx, http_client);
    const client = http_client.client();

    var results = mere.search.searchPackagesWithPolicy(ctx, term, client, sync_policy) catch |err| {
        return try command.errorResult(ctx, err, null);
    };
    if (results.items.len == 0) {
        results.deinit(ctx.allocator);
        return types.CommandResult{
            .success = false,
            .exit_code = 1,
            .message = try ctx.allocator.print("no packages found matching '{s}'", .{term}),
        };
    }
    errdefer {
        for (results.items) |*r| r.deinit(ctx.allocator);
        results.deinit(ctx.allocator);
    }

    return .{ .payload = .{ .search_hits = try results.toOwnedSlice(ctx.allocator) } };
}

pub fn createCommand(allocator: std.mem.Allocator) !*command.Command {
    const cmd = try allocator.create(command.Command);
    cmd.* = command.Command.init(allocator, search_meta, handleSearch);
    return cmd;
}
