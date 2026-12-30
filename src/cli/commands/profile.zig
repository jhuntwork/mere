const std = @import("std");
const mere = @import("mere");
const types = @import("../types.zig");
const payload = @import("../payload.zig");
const command = @import("../command.zig");
const MereError = mere.errors.MereError;
const path = mere.path;
const emit = mere.ui.emit;

// Import profile-related modules
const profile_mod = mere.profile;
const generation_mod = mere.generation;

/// Profile command metadata
const profile_meta = command.CommandMeta{
    .group = "Package Management",
    .order = 60,
    .name = "profile",
    .description = "Manage profiles",
};

fn profileCreationSegments(
    ctx: *mere.Context,
    profile_name: []const u8,
    base_name: ?[]const u8,
) !types.CommandResult {
    if (base_name) |base| {
        const segments = [_]mere.ui.Segment{
            .{ .text = "profile ", .kind = .normal },
            .{ .text = "created", .kind = .success },
            .{ .text = ": '", .kind = .normal },
            .{ .text = profile_name, .kind = .detail },
            .{ .text = "' from '", .kind = .normal },
            .{ .text = base, .kind = .detail },
            .{ .text = "' (cloned)", .kind = .normal },
        };
        return types.CommandResult.createSuccessSegments(ctx.allocator, &segments);
    }

    const segments = [_]mere.ui.Segment{
        .{ .text = "profile ", .kind = .normal },
        .{ .text = "created", .kind = .success },
        .{ .text = ": '", .kind = .normal },
        .{ .text = profile_name, .kind = .detail },
        .{ .text = "' (empty)", .kind = .normal },
    };
    return types.CommandResult.createSuccessSegments(ctx.allocator, &segments);
}

/// List subcommand metadata
const list_meta = command.CommandMeta{
    .name = "list",
    .description = "List all profiles",
    .result = .profiles,
    .examples = &[_]types.Example{
        .{ .command = "mere profile list", .description = "List every profile and its active generation" },
    },
};

/// Packages subcommand metadata
const packages_meta = command.CommandMeta{
    .name = "packages",
    .description = "List packages in a profile's active state",
    .flags = &[_]types.Flag{
        .{
            .name = "profile",
            .short = 'p',
            .description = "Profile to inspect (default: system)",
            .flag_type = .string,
            .value_name = "name",
        },
    },
    .examples = &[_]types.Example{
        .{ .command = "mere profile packages -p dev", .description = "List the packages active in the profile named dev" },
    },
};

/// Create subcommand metadata
const create_meta = command.CommandMeta{
    .name = "create",
    .description = "Create a new profile",
    .args = &[_]types.Arg{
        .{
            .name = "name",
            .description = "Name of the profile to create",
            .required = true,
        },
    },
    .flags = &[_]types.Flag{
        .{
            .name = "from",
            .description = "Clone from an existing profile's active realized state",
            .flag_type = .string,
        },
    },
};

/// Delete subcommand metadata
const delete_meta = command.CommandMeta{
    .name = "delete",
    .description = "Delete a profile",
    .args = &[_]types.Arg{
        .{
            .name = "name",
            .description = "Name of the profile to delete",
            .required = true,
        },
    },
};

/// Apply subcommand metadata
const apply_meta = command.CommandMeta{
    .name = "apply",
    .description = "Apply a profile.kdl to a profile",
    .result = .change,
    .args = &[_]types.Arg{
        .{
            .name = "file",
            .description = "Path to profile.kdl file",
            .required = true,
        },
    },
    .flags = &[_]types.Flag{
        .{
            .name = "profile",
            .short = 'p',
            .description = "Target profile name (default: system)",
            .flag_type = .string,
            .value_name = "name",
        },
    },
    .examples = &[_]types.Example{
        .{ .command = "mere profile apply -p dev profile.kdl", .description = "Make the profile named dev match profile.kdl" },
    },
};

/// Lock subcommand metadata
const lock_meta = command.CommandMeta{
    .name = "lock",
    .description = "Write a profile.kdl's resolved packages into the file, keeping what it asks for",
    .args = &[_]types.Arg{
        .{
            .name = "file",
            .description = "Path to profile.kdl file (default: ./profile.kdl)",
            .required = false,
        },
    },
    .flags = &[_]types.Flag{
        .{
            .name = "update",
            .description = "Resolve every requested package again from its intent, ignoring the file's locked state",
            .flag_type = .bool,
        },
    },
    .examples = &[_]types.Example{
        .{ .command = "mere profile lock", .description = "Write the exact packages ./profile.kdl resolves to into it" },
        .{ .command = "mere profile lock --update", .description = "Move a locked ./profile.kdl to the newest packages its entries allow" },
    },
};

/// Main profile command handler
fn handleProfile(ctx: *mere.Context, args: *const types.ParsedArgs) MereError!types.CommandResult {
    _ = ctx;
    _ = args;
    return types.CommandResult{ .success = true };
}

/// List profiles handler
pub fn handleList(ctx: *mere.Context, args: *const types.ParsedArgs) MereError!types.CommandResult {
    _ = args;

    const profiles_dir = std.fs.path.join(ctx.allocator, &.{ ctx.root_path, "mere", "profiles" }) catch {
        return MereError.OutOfMemory;
    };
    defer ctx.allocator.free(profiles_dir);

    var dir = path.openExistingDir(profiles_dir) catch |err| {
        return switch (err) {
            error.FileNotFound => .{ .payload = .{ .profiles = null } },
            else => {
                ctx.withDiagnosticContext(mere.errors.DiagnosticContext.init().withSubject(profiles_dir));
                return try command.errorResult(ctx, err, "failed to open profiles directory");
            },
        };
    };
    defer dir.close(path.currentIo());

    // Plain defers, not errdefer: a failure below returns an error result,
    // not a Zig error. The names are owned here until the payload takes
    // them at the end.
    var names: std.ArrayList([]const u8) = .empty;
    defer {
        for (names.items) |name| ctx.allocator.free(name);
        names.deinit(ctx.allocator);
    }
    var profiles: std.ArrayList(payload.ProfileSummary) = .empty;
    defer profiles.deinit(ctx.allocator);

    var iter = dir.iterate();
    while (iter.next(path.currentIo()) catch |err| {
        ctx.withDiagnosticContext(mere.errors.DiagnosticContext.init().withSubject(profiles_dir));
        return try command.errorResult(ctx, err, "failed to enumerate profiles");
    }) |entry| {
        if (entry.kind != .directory) continue;
        try names.ensureUnusedCapacity(ctx.allocator, 1);
        names.appendAssumeCapacity(try ctx.allocator.dupe(u8, entry.name));
    }
    // Read the profiles in the order they are listed, so the warnings
    // printed along the way come in that order too.
    std.mem.sort([]const u8, names.items, {}, nameLessThan);

    for (names.items) |profile_name| {
        const profile_path = std.fs.path.join(ctx.allocator, &.{ profiles_dir, profile_name }) catch {
            return MereError.OutOfMemory;
        };
        defer ctx.allocator.free(profile_path);

        const state: payload.ProfileSummary.State = if (std.mem.eql(u8, profile_name, "system")) blk: {
            const current_gen = generation_mod.getCurrentGeneration(profile_path) catch |err| {
                ctx.setDiagnosticContextFmt(profile_path, "failed to read current generation: {s}", .{@errorName(err)});
                return try command.errorResult(ctx, err, "failed to read current generation");
            };
            const store_root = std.fs.path.join(ctx.allocator, &.{ ctx.root_path, "mere", "store" }) catch {
                return MereError.OutOfMemory;
            };
            defer ctx.allocator.free(store_root);
            const generations = generation_mod.listGenerations(ctx.allocator, store_root, profile_path) catch |err| {
                ctx.setDiagnosticContextFmt(profile_path, "failed to list generations: {s}", .{@errorName(err)});
                return try command.errorResult(ctx, err, "failed to list generations");
            };
            defer ctx.allocator.free(generations);
            break :blk .{ .system = .{ .current = current_gen, .generations = generations.len } };
        } else try namedProfileState(ctx, profile_name, profile_path);

        try profiles.append(ctx.allocator, .{ .name = profile_name, .state = state });
    }

    const listed = try profiles.toOwnedSlice(ctx.allocator);
    // The payload owns the names now.
    names.clearRetainingCapacity();
    return .{ .payload = .{ .profiles = listed } };
}

/// A named profile's state for the listing. A profile that is broken or
/// cannot be read is reported as such, so one profile cannot hide the
/// others; a change awaiting adoption is also warned about (§15.3.1).
fn namedProfileState(ctx: *mere.Context, profile_name: []const u8, profile_path: []const u8) MereError!payload.ProfileSummary.State {
    const store_root = std.fs.path.join(ctx.allocator, &.{ ctx.root_path, "mere", "store" }) catch {
        return MereError.OutOfMemory;
    };
    defer ctx.allocator.free(store_root);
    const summary = mere.profile_layout.summarize(ctx, store_root, profile_path) catch |err| return switch (err) {
        error.OutOfMemory => MereError.OutOfMemory,
        error.PermissionDenied => .{ .unreadable = "permission denied" },
        error.FileSystem => .{ .unreadable = "it could not be read" },
    };
    if (summary.awaiting_adoption) warnAwaitingAdoption(ctx, profile_name);
    return switch (summary.active) {
        .none => .empty,
        .realization => |r| .{ .published = .{
            .current = r.generation,
            .generations = summary.generations,
            .awaiting_adoption = summary.awaiting_adoption,
        } },
        .broken => |why| .{ .broken = .{
            .reason = why.describe(),
            .generations = summary.generations,
            .awaiting_adoption = summary.awaiting_adoption,
        } },
    };
}

/// Warn that a named profile holds a change an older release made, which
/// is not in effect until it is adopted (§15.3.1).
pub fn warnAwaitingAdoption(ctx: *mere.Context, profile_name: []const u8) void {
    const segments = [_]mere.ui.Segment{
        .{ .text = "profile '", .kind = .normal },
        .{ .text = profile_name, .kind = .detail },
        .{ .text = "' holds a change from an older release that is not in effect yet; its next change or `mere store clean` adopts it", .kind = .normal },
    };
    emit.logSegmentsSeverity(ctx, .profile, .warn, &segments);
}

fn nameLessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

/// List package names and versions from a profile's active realized state.
pub fn handlePackages(ctx: *mere.Context, args: *const types.ParsedArgs) MereError!types.CommandResult {
    const profile_name = args.getString("profile") orelse "system";
    const profile_dir = std.fs.path.join(ctx.allocator, &.{ ctx.root_path, "mere", "profiles", profile_name }) catch {
        return MereError.OutOfMemory;
    };
    defer ctx.allocator.free(profile_dir);

    var profile_dir_handle = path.openExistingDir(profile_dir) catch |err| {
        ctx.withDiagnosticContext(mere.errors.DiagnosticContext.init().withSubject(profile_dir));
        if (err == error.FileNotFound) {
            return try command.errorResult(ctx, MereError.InvalidInput, "profile does not exist");
        }
        return try command.errorResult(ctx, err, "failed to open profile");
    };
    profile_dir_handle.close(path.currentIo());

    const store_root = std.fs.path.join(ctx.allocator, &.{ ctx.root_path, "mere", "store" }) catch {
        return MereError.OutOfMemory;
    };
    defer ctx.allocator.free(store_root);

    var active_generation: ?u32 = null;
    const active_path = if (std.mem.eql(u8, profile_name, "system")) blk: {
        active_generation = generation_mod.getCurrentGeneration(profile_dir) catch |err| {
            ctx.setDiagnosticContextFmt(profile_dir, "failed to read current generation: {s}", .{@errorName(err)});
            return try command.errorResult(ctx, err, "failed to read current generation");
        };
        const generation = active_generation orelse {
            return types.CommandResult{
                .success = true,
                .message = try ctx.allocator.print("Profile '{s}' has no active generation", .{profile_name}),
            };
        };
        break :blk generation_mod.getGenerationPath(ctx.allocator, profile_dir, generation) catch return MereError.OutOfMemory;
    } else blk: {
        const active_dir = mere.profile_layout.activeDir(ctx, store_root, profile_dir) catch |err| {
            return try command.errorResult(ctx, err, "failed to inspect profile state");
        } orelse {
            return types.CommandResult{
                .success = true,
                .message = try ctx.allocator.print("Profile '{s}' has no active realized state", .{profile_name}),
            };
        };
        break :blk active_dir;
    };
    defer ctx.allocator.free(active_path);

    var manifest = generation_mod.readManifest(ctx.allocator, store_root, active_path) catch |err| {
        ctx.withDiagnosticContext(mere.errors.DiagnosticContext.init().withSubject(active_path));
        return try command.errorResult(ctx, err, "failed to read active profile manifest");
    };
    defer manifest.deinit();

    const packages = ctx.allocator.dupe(generation_mod.PackageEntry, manifest.packages.items) catch {
        return MereError.OutOfMemory;
    };
    defer ctx.allocator.free(packages);
    std.mem.sort(generation_mod.PackageEntry, packages, {}, struct {
        fn lessThan(_: void, left: generation_mod.PackageEntry, right: generation_mod.PackageEntry) bool {
            const name_order = std.mem.order(u8, left.name, right.name);
            if (name_order != .eq) return name_order == .lt;
            const version_order = std.mem.order(u8, left.version, right.version);
            if (version_order != .eq) return version_order == .lt;
            return left.release < right.release;
        }
    }.lessThan);

    var output: std.ArrayList(u8) = .empty;
    defer output.deinit(ctx.allocator);
    var out_buf: std.Io.Writer.Allocating = .fromArrayList(ctx.allocator, &output);
    const out = &out_buf.writer;

    if (active_generation) |generation| {
        out.print("Packages in profile '{s}' (gen-{d}):\n", .{ profile_name, generation }) catch return MereError.OutOfMemory;
    } else {
        out.print("Packages in profile '{s}':\n", .{profile_name}) catch return MereError.OutOfMemory;
    }

    if (packages.len == 0) {
        out.writeAll("  (none)\n") catch return MereError.OutOfMemory;
    } else {
        for (packages) |pkg| {
            out.print("  {s} {s}-{d}\n", .{ pkg.name, pkg.version, pkg.release }) catch return MereError.OutOfMemory;
        }
    }
    output = out_buf.toArrayList();

    return types.CommandResult{
        .success = true,
        .message = try ctx.allocator.dupe(u8, output.items),
    };
}

/// Create profile handler
pub fn handleCreate(ctx: *mere.Context, args: *const types.ParsedArgs) MereError!types.CommandResult {
    if (args.positional.len < 1) {
        return MereError.MissingArgument;
    }

    const profile_name = args.positional[0];

    // Validate profile name
    if (std.mem.eql(u8, profile_name, "system")) {
        return types.CommandResult{
            .success = false,
            .exit_code = 2,
            .message = try ctx.allocator.dupe(u8, "Cannot create profile named 'system' - it is reserved"),
        };
    }

    // Check for invalid characters
    for (profile_name) |c| {
        if (c == '/' or c == '\x00') {
            return types.CommandResult{
                .success = false,
                .exit_code = 2,
                .message = try ctx.allocator.dupe(u8, "Invalid profile name: contains invalid characters"),
            };
        }
    }

    if (profile_name.len == 0 or profile_name.len > 64) {
        return types.CommandResult{
            .success = false,
            .exit_code = 2,
            .message = try ctx.allocator.dupe(u8, "Invalid profile name: must be 1-64 characters"),
        };
    }

    if (try command.acquireStoreLockOrResult(ctx)) |result| return result;
    defer ctx.releaseStoreLock();

    const profiles_dir = std.fs.path.join(ctx.allocator, &.{ ctx.root_path, "mere", "profiles" }) catch {
        return MereError.OutOfMemory;
    };
    defer ctx.allocator.free(profiles_dir);

    const profile_path = std.fs.path.join(ctx.allocator, &.{ profiles_dir, profile_name }) catch {
        return MereError.OutOfMemory;
    };
    defer ctx.allocator.free(profile_path);

    // Check if profile already exists
    if (path.openExistingDir(profile_path)) |d| {
        @constCast(&d).close(path.currentIo());
        return types.CommandResult{
            .success = false,
            .exit_code = 2,
            .message = try ctx.allocator.print("Profile '{s}' already exists", .{profile_name}),
        };
    } else |_| {
        // Profile doesn't exist, continue
    }

    const from_profile = args.getString("from");

    if (from_profile) |base_name| {
        // Clone from existing profile
        const base_path = std.fs.path.join(ctx.allocator, &.{ profiles_dir, base_name }) catch {
            return MereError.OutOfMemory;
        };
        defer ctx.allocator.free(base_path);

        // Check base profile exists
        var base_dir = path.openExistingDir(base_path) catch |err| {
            return switch (err) {
                error.FileNotFound => types.CommandResult{
                    .success = false,
                    .exit_code = 2,
                    .message = try ctx.allocator.print("Base profile '{s}' does not exist", .{base_name}),
                },
                else => {
                    ctx.withDiagnosticContext(mere.errors.DiagnosticContext.init().withSubject(base_path));
                    return try command.errorResult(ctx, err, "failed to open base profile");
                },
            };
        };
        base_dir.close(path.currentIo());

        const store_root = std.fs.path.join(ctx.allocator, &.{ ctx.root_path, "mere", "store" }) catch {
            return MereError.OutOfMemory;
        };
        defer ctx.allocator.free(store_root);

        const base_realization_path = if (std.mem.eql(u8, base_name, "system")) blk: {
            const current_gen = generation_mod.getCurrentGeneration(base_path) catch |err| {
                ctx.withDiagnosticContext(mere.errors.DiagnosticContext.init().withSubject(base_path));
                return try command.errorResult(ctx, err, "failed to read base profile generation");
            } orelse {
                return types.CommandResult{
                    .success = false,
                    .exit_code = 2,
                    .message = try ctx.allocator.print("Base profile '{s}' has no current generation", .{base_name}),
                };
            };

            break :blk generation_mod.getGenerationPath(ctx.allocator, base_path, current_gen) catch return MereError.OutOfMemory;
        } else blk: {
            const active_dir = mere.profile_layout.activeDir(ctx, store_root, base_path) catch |err| {
                return try command.errorResult(ctx, err, "failed to inspect base profile state");
            } orelse {
                return types.CommandResult{
                    .success = false,
                    .exit_code = 2,
                    .message = try ctx.allocator.print("Base profile '{s}' has no realized state", .{base_name}),
                };
            };
            break :blk active_dir;
        };
        defer ctx.allocator.free(base_realization_path);

        var manifest = generation_mod.readManifest(ctx.allocator, store_root, base_realization_path) catch |err| {
            ctx.withDiagnosticContext(mere.errors.DiagnosticContext.init().withSubject(base_realization_path));
            return try command.errorResult(ctx, err, "failed to read base profile manifest");
        };
        defer manifest.deinit();

        // Create new profile directory
        path.ensureDirExists(profile_path) catch |err| {
            ctx.withDiagnosticContext(mere.errors.DiagnosticContext.init().withSubject(profile_path));
            return try command.errorResult(ctx, err, "failed to create profile directory");
        };

        // Build package entries for the new generation
        var packages: std.ArrayList(generation_mod.PackageEntry) = .empty;
        defer packages.deinit(ctx.allocator);

        for (manifest.packages.items) |pkg| {
            packages.append(ctx.allocator, .{
                .name = pkg.name,
                .version = pkg.version,
                .release = pkg.release,
                .arch = pkg.arch,
                .store_path = pkg.store_path,
                .content_hash = pkg.content_hash,
            }) catch {
                return MereError.OutOfMemory;
            };
        }

        _ = profile_mod.publishNamedGeneration(
            ctx,
            profile_path,
            store_root,
            packages.items,
        ) catch |err| {
            return try command.errorResult(ctx, err, "failed to publish the profile's first generation");
        };

        return try profileCreationSegments(ctx, profile_name, base_name);
    } else {
        // Create empty profile
        path.ensureDirExists(profile_path) catch |err| {
            ctx.withDiagnosticContext(mere.errors.DiagnosticContext.init().withSubject(profile_path));
            return try command.errorResult(ctx, err, "failed to create profile directory");
        };

        return try profileCreationSegments(ctx, profile_name, null);
    }
}

/// Delete profile handler
pub fn handleDelete(ctx: *mere.Context, args: *const types.ParsedArgs) MereError!types.CommandResult {
    if (args.positional.len < 1) {
        return MereError.MissingArgument;
    }

    const profile_name = args.positional[0];

    // Cannot delete system profile
    if (std.mem.eql(u8, profile_name, "system")) {
        return types.CommandResult{
            .success = false,
            .exit_code = 2,
            .message = try ctx.allocator.dupe(u8, "Cannot delete the system profile"),
        };
    }

    if (try command.acquireStoreLockOrResult(ctx)) |result| return result;
    defer ctx.releaseStoreLock();

    const profiles_dir = std.fs.path.join(ctx.allocator, &.{ ctx.root_path, "mere", "profiles" }) catch {
        return MereError.OutOfMemory;
    };
    defer ctx.allocator.free(profiles_dir);

    const profile_path = std.fs.path.join(ctx.allocator, &.{ profiles_dir, profile_name }) catch {
        return MereError.OutOfMemory;
    };
    defer ctx.allocator.free(profile_path);

    // Check profile exists
    var dir = path.openExistingDir(profile_path) catch |err| {
        return switch (err) {
            error.FileNotFound => types.CommandResult{
                .success = false,
                .exit_code = 2,
                .message = try ctx.allocator.print("Profile '{s}' does not exist", .{profile_name}),
            },
            else => {
                ctx.withDiagnosticContext(mere.errors.DiagnosticContext.init().withSubject(profile_path));
                return try command.errorResult(ctx, err, "failed to open profile");
            },
        };
    };
    dir.close(path.currentIo());

    // Delete profile directory recursively
    path.deleteTreeAbsolute(profile_path) catch |err| {
        ctx.withDiagnosticContext(mere.errors.DiagnosticContext.init().withSubject(profile_path));
        return try command.errorResult(ctx, err, "failed to delete profile directory");
    };

    const delete_segments = [_]mere.ui.Segment{
        .{ .text = "profile ", .kind = .normal },
        .{ .text = "deleted", .kind = .success },
        .{ .text = ": '", .kind = .normal },
        .{ .text = profile_name, .kind = .detail },
        .{ .text = "'", .kind = .normal },
    };
    return types.CommandResult.createSuccessSegments(ctx.allocator, &delete_segments);
}

/// Apply handler - reads a profile.kdl and installs its packages to a profile
pub fn handleApply(ctx: *mere.Context, args: *const types.ParsedArgs) MereError!types.CommandResult {
    if (args.positional.len < 1) {
        return MereError.MissingArgument;
    }

    const file_path = args.positional[0];
    const profile_name = args.getString("profile") orelse "system";

    if (try command.acquireStoreLockOrResult(ctx)) |result| return result;
    defer ctx.releaseStoreLock();

    const change = try payload.Change.begin(ctx, profile_name, false);
    // Copied before any work, so a failed allocation cannot report failure
    // for a profile that was applied.
    change.applied_from = change.plans.allocator().dupe(u8, file_path) catch {
        change.abandon(ctx);
        return MereError.OutOfMemory;
    };
    // Whether activation was deferred is recorded in the change.
    _ = performApply(ctx, file_path, profile_name) catch |err| {
        change.abandon(ctx);
        return try command.errorResult(ctx, err, null);
    };
    return .{ .payload = change.finish(ctx) };
}

fn performApply(ctx: *mere.Context, file_path: []const u8, profile_name: []const u8) !mere.install.InstallCommandOutcome {
    const specs = generation_mod.readProfilePackageSpecs(ctx, file_path) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return ctx.remapOrFail(err, error.InvalidInput, file_path, "the profile file could not be read");
    };
    defer {
        for (specs) |*s| @constCast(s).deinit(ctx.allocator);
        ctx.allocator.free(specs);
    }
    if (specs.len == 0) return ctx.fail(error.InvalidInput, file_path, "the profile file names no packages");

    _ = try ctx.getConfig();
    var http_client = try mere.download.HttpTransferClient.init(ctx, command.user_agent);
    defer mere.download.HttpTransferClient.cleanupFn(ctx, http_client);
    const client = http_client.client();

    return try mere.install.applyProfileSpecs(ctx, specs, client, profile_name);
}

/// Lock handler - resolves a profile.kdl and writes the resolution into it.
/// It installs nothing and changes no profile, so it takes no store lock.
pub fn handleLock(ctx: *mere.Context, args: *const types.ParsedArgs) MereError!types.CommandResult {
    const file_path = if (args.positional.len > 0) args.positional[0] else "profile.kdl";
    const mode: mere.install.LockMode = if (args.getBool("update")) .update else .reproduce;
    return performLock(ctx, file_path, mode) catch |err| {
        return try command.errorResult(ctx, err, null);
    };
}

fn performLock(ctx: *mere.Context, file_path: []const u8, mode: mere.install.LockMode) !types.CommandResult {
    const io = path.currentIo();
    const cwd = std.Io.Dir.cwd();
    // Write through a symlink to the file it names, so a profile.kdl linked
    // from elsewhere is updated rather than replaced by a copy.
    const target = cwd.realPathFileAlloc(io, file_path, ctx.allocator) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return ctx.fail(error.InvalidInput, file_path, "the profile file could not be found or opened");
    };
    defer ctx.allocator.free(target);
    const original = readWholeFile(ctx, target) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return ctx.fail(error.InvalidInput, file_path, "the profile file could not be read");
    };
    defer ctx.allocator.free(original);

    const specs = generation_mod.parseProfilePackageSpecs(ctx.allocator, original) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return ctx.fail(error.InvalidInput, file_path, "the profile file is not a valid profile.kdl");
    };
    defer {
        for (specs) |*s| @constCast(s).deinit(ctx.allocator);
        ctx.allocator.free(specs);
    }
    if (specs.len == 0) return ctx.fail(error.InvalidInput, file_path, "the profile file names no packages");

    _ = try ctx.getConfig();
    var http_client = try mere.download.HttpTransferClient.init(ctx, command.user_agent);
    defer mere.download.HttpTransferClient.cleanupFn(ctx, http_client);

    var manifest = try mere.install.lockPackageSpecs(ctx, specs, http_client.client(), mode);
    defer manifest.deinit();
    // Edit the file's package entries in place; a layout the scanner cannot
    // follow is rewritten in canonical form, which loses its comments.
    const encoded = (try manifest.encodeLockInPlace(ctx.allocator, original)) orelse blk: {
        const segments = [_]mere.ui.Segment{
            .{ .text = "could not keep the layout of ", .kind = .normal },
            .{ .text = file_path, .kind = .detail },
            .{ .text = "; writing it in canonical form, without its comments", .kind = .normal },
        };
        emit.logSegmentsSeverity(ctx, .profile, .warn, &segments);
        break :blk try manifest.encodeLock(ctx.allocator);
    };
    defer ctx.allocator.free(encoded);
    replaceFile(ctx, file_path, target, original, encoded) catch |err| switch (err) {
        error.OutOfMemory, error.InvalidInput => return err,
        // The file changed size between the stat and the read.
        error.FileChanged => return ctx.fail(error.InvalidInput, file_path, "the profile file changed while it was being locked; it was left as it is, run the command again"),
        error.DirectorySyncFailed => return ctx.fail(error.FileSystem, file_path, "the profile file was locked, but its directory could not be synced, so the change may not survive a crash"),
        else => return ctx.fail(error.FileSystem, file_path, "the locked profile file could not be written; the original was left as it is"),
    };

    const count = try std.fmt.allocPrint(ctx.allocator, "{d}", .{manifest.packages.items.len});
    defer ctx.allocator.free(count);
    const segments = [_]mere.ui.Segment{
        .{ .text = "profile ", .kind = .normal },
        .{ .text = "locked", .kind = .success },
        .{ .text = ": ", .kind = .normal },
        .{ .text = file_path, .kind = .detail },
        .{ .text = " (", .kind = .normal },
        .{ .text = count, .kind = .detail },
        .{ .text = " packages)", .kind = .normal },
    };
    return types.CommandResult.createSuccessSegments(ctx.allocator, &segments);
}

fn readWholeFile(ctx: *mere.Context, absolute_path: []const u8) ![]u8 {
    const io = path.currentIo();
    var file = try std.Io.Dir.openFileAbsolute(io, absolute_path, .{});
    defer file.close(io);
    const stat = try file.stat(io);
    const content = try ctx.allocator.alloc(u8, @intCast(stat.size));
    errdefer ctx.allocator.free(content);
    if (try file.readPositionalAll(io, content, 0) != stat.size) return error.FileChanged;
    return content;
}

/// Replace the file at `target` (absolute, symlinks resolved) with `bytes`
/// so that, even across a crash, it holds either the old or the new content:
/// write a sibling temporary file with the original's permissions, sync it,
/// rename it over the original and sync the directory. If the file no longer
/// holds `original`, someone edited it while it was being resolved, and it is
/// left alone.
pub fn replaceFile(ctx: *mere.Context, file_path: []const u8, target: []const u8, original: []const u8, bytes: []const u8) !void {
    const io = path.currentIo();
    const dir_path = std.fs.path.dirname(target) orelse "/";
    var dir = try std.Io.Dir.openDirAbsolute(io, dir_path, .{ .iterate = true });
    defer dir.close(io);
    const base = std.fs.path.basename(target);

    const permissions = blk: {
        var file = try dir.openFile(io, base, .{});
        defer file.close(io);
        break :blk (try file.stat(io)).permissions;
    };

    var nonce: [8]u8 = undefined;
    io.random(&nonce);
    const tmp_name = try std.fmt.allocPrint(ctx.allocator, ".{s}.lock-{x}", .{ base, nonce });
    defer ctx.allocator.free(tmp_name);
    {
        var file = try dir.createFile(io, tmp_name, .{ .exclusive = true });
        defer file.close(io);
        errdefer ctx.ignore(dir.deleteFile(io, tmp_name), "removing a partial lock file");
        try file.writeStreamingAll(io, bytes);
        try file.setPermissions(io, permissions);
        try file.sync(io);
    }
    errdefer ctx.ignore(dir.deleteFile(io, tmp_name), "removing an unused lock file");

    const current = try readWholeFile(ctx, target);
    defer ctx.allocator.free(current);
    if (!std.mem.eql(u8, current, original)) {
        return ctx.fail(error.InvalidInput, file_path, "the profile file changed while it was being locked; it was left as it is, run the command again");
    }

    try std.Io.Dir.rename(dir, tmp_name, dir, base, io);
    // The new content is in place from here on: a failure now must not be
    // reported as having kept the original.
    const dir_file = std.Io.File{ .handle = dir.handle, .flags = .{ .nonblocking = false } };
    dir_file.sync(io) catch |err| return ctx.remap(err, error.DirectorySyncFailed);
}

/// Create the profile command with its subcommands
pub fn createCommand(allocator: std.mem.Allocator) !*command.Command {
    const profile_cmd = try allocator.create(command.Command);
    profile_cmd.* = command.Command.init(allocator, profile_meta, handleProfile);

    const list_cmd = try allocator.create(command.Command);
    list_cmd.* = command.Command.init(allocator, list_meta, handleList);

    const packages_cmd = try allocator.create(command.Command);
    packages_cmd.* = command.Command.init(allocator, packages_meta, handlePackages);

    const create_cmd = try allocator.create(command.Command);
    create_cmd.* = command.Command.init(allocator, create_meta, handleCreate);

    const delete_cmd = try allocator.create(command.Command);
    delete_cmd.* = command.Command.init(allocator, delete_meta, handleDelete);

    const apply_cmd = try allocator.create(command.Command);
    apply_cmd.* = command.Command.init(allocator, apply_meta, handleApply);

    try profile_cmd.addSubcommand(list_cmd);
    try profile_cmd.addSubcommand(packages_cmd);
    try profile_cmd.addSubcommand(create_cmd);
    try profile_cmd.addSubcommand(delete_cmd);
    try profile_cmd.addSubcommand(apply_cmd);

    const lock_cmd = try allocator.create(command.Command);
    lock_cmd.* = command.Command.init(allocator, lock_meta, handleLock);
    try profile_cmd.addSubcommand(lock_cmd);

    return profile_cmd;
}
