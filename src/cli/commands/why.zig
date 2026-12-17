//! `mere why`: why a package is installed in a profile.

const std = @import("std");
const mere = @import("mere");
const download = mere.download;
const types = @import("../types.zig");
const payload = @import("../payload.zig");
const command = @import("../command.zig");
const MereError = types.MereError;

const why_meta = command.CommandMeta{
    .group = "Package Management",
    .order = 45,
    .name = "why",
    .description = "Show why a package is installed: asked for, or needed by which requested packages",
    .result = .why,
    .args = &[_]types.Arg{
        .{ .name = "package", .description = "Installed package to explain", .required = true },
    },
    .flags = &[_]types.Flag{
        .{
            .name = "profile",
            .short = 'p',
            .description = "Profile to look in (default: system)",
            .flag_type = .string,
        },
    },
    .examples = &[_]types.Example{
        .{ .command = "mere why zlib-ng", .description = "Show which requested packages need zlib-ng in the system profile" },
        .{ .command = "mere why -p dev zlib-ng", .description = "The same for the profile named dev" },
    },
};

pub fn handleWhy(ctx: *mere.Context, args: *const types.ParsedArgs) MereError!types.CommandResult {
    if (args.positional.len == 0) return MereError.MissingArgument;
    const name = args.positional[0];
    const profile_name = args.getString("profile") orelse "system";

    const why = explain(ctx, name, profile_name) catch |err| {
        // PackageNotFound's own text says no repository has it, which is
        // not what this command looked for.
        const summary: ?[]const u8 = switch (err) {
            error.NotInstalled => "package is not installed",
            error.NothingInstalled => "profile has nothing installed",
            error.NotResolved => "the repositories no longer offer this package",
            else => null,
        };
        return try command.errorResult(ctx, err, summary);
    };
    return .{ .success = true, .payload = .{ .why = why } };
}

fn explain(ctx: *mere.Context, name: []const u8, profile_name: []const u8) !*payload.Why {
    _ = try ctx.getConfig();
    var http_client = try download.HttpTransferClient.init(ctx, command.user_agent);
    defer download.HttpTransferClient.cleanupFn(ctx, http_client);

    // What is installed is known without the repositories, so a name that
    // is not installed fails before anything is resolved.
    var manifest_data = (try mere.install.loadInstalledManifest(ctx, profile_name)) orelse
        return ctx.failWith(error.NothingInstalled, .{ .code = .no_generation, .subject = profile_name }, "it has no current generation or published packages", .{});
    const entry = for (manifest_data.packages.items, 0..) |pkg, i| {
        if (std.mem.eql(u8, pkg.name, name)) break i;
    } else {
        manifest_data.deinit();
        return ctx.failWith(error.NotInstalled, .{ .code = .package_not_found, .subject = name }, "in profile '{s}'", .{profile_name});
    };

    var installed = try mere.install.resolveInstalledProfile(ctx, manifest_data, http_client.client());
    defer installed.deinit();

    const target = installed.manifest.packages.items[entry].name;
    const resolved_target = for (installed.resolution.plan.sorted) |resolved| {
        if (std.mem.eql(u8, resolved.pkg.name orelse "", target)) break true;
    } else false;
    if (!resolved_target) {
        // Without it in the resolution there is nothing to say what needs
        // it, and "no requested package needs it" would be a guess.
        return ctx.failWith(error.NotResolved, .{ .code = .no_metadata, .subject = name }, "it is installed in profile '{s}', but resolving the profile again no longer includes it", .{profile_name});
    }

    if (!installed.matches_installed) {
        mere.ui.emit.logLineSeverity(ctx, null, .warn, "the repositories no longer offer every installed version; dependencies are those of the versions they offer");
    }

    const sorted = installed.resolution.plan.sorted;
    const nodes = try ctx.allocator.alloc(mere.dependents.Node, sorted.len);
    defer ctx.allocator.free(nodes);
    for (sorted, nodes) |resolved, *node| node.* = .{
        .name = resolved.pkg.name orelse "",
        .dependencies = resolved.dependency_names,
    };
    var requested: std.ArrayList([]const u8) = .empty;
    defer requested.deinit(ctx.allocator);
    for (installed.manifest.packages.items) |pkg| {
        if (pkg.requested) try requested.append(ctx.allocator, pkg.name);
    }

    const pkg = installed.manifest.packages.items[entry];
    var answer = try mere.dependents.explain(ctx.allocator, nodes, requested.items, pkg.name);
    defer answer.deinit();

    // The answer borrows from the resolution, which is freed on return.
    const why = try payload.Why.create(ctx.allocator);
    errdefer why.destroy(ctx.allocator);
    const a = why.arena.allocator();
    const chains = try a.alloc([]const []const u8, answer.chains.len);
    for (answer.chains, chains) |chain, *copy| copy.* = try dupeNames(a, chain);
    why.profile = try a.dupe(u8, profile_name);
    why.package = try a.dupe(u8, pkg.name);
    why.version = try a.dupe(u8, pkg.version);
    why.release = pkg.release;
    why.requested = pkg.requested;
    why.needed_by = try dupeNames(a, answer.needed_by);
    why.chains = chains;
    why.matches_installed = installed.matches_installed;
    return why;
}

fn dupeNames(a: std.mem.Allocator, names: []const []const u8) ![]const []const u8 {
    const copy = try a.alloc([]const u8, names.len);
    for (names, copy) |name, *c| c.* = try a.dupe(u8, name);
    return copy;
}

pub fn createCommand(allocator: std.mem.Allocator) !*command.Command {
    const cmd = try allocator.create(command.Command);
    cmd.* = command.Command.init(allocator, why_meta, handleWhy);
    return cmd;
}
