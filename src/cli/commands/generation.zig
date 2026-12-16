const std = @import("std");
const mere = @import("mere");
const types = @import("../types.zig");
const command = @import("../command.zig");
const payload = @import("../payload.zig");
const MereError = mere.errors.MereError;
const emit = mere.ui.emit;
const path = mere.path;

// Import generation-related modules
const activation = @import("mere").activation;
const gcroots = @import("mere").gcroots;
const generation_mod = @import("mere").generation;
const profile_layout = @import("mere").profile_layout;

fn emitGenerationActivationStatus(
    ctx: *mere.Context,
    gen_num: u32,
    etc_copied: ?usize,
    etc_unchanged: ?usize,
    etc_differing: ?usize,
    boot_artifacts_staged: ?usize,
) void {
    var gen_buf: [32]u8 = undefined;
    const gen_text = std.mem.print(&gen_buf, "{d}", .{gen_num}) catch return;

    if (etc_copied != null and etc_unchanged != null and etc_differing != null) {
        var copied_buf: [32]u8 = undefined;
        var unchanged_buf: [32]u8 = undefined;
        var differing_buf: [32]u8 = undefined;
        var boot_buf: [32]u8 = undefined;
        const copied_text = std.mem.print(&copied_buf, "{d}", .{etc_copied.?}) catch return;
        const unchanged_text = std.mem.print(&unchanged_buf, "{d}", .{etc_unchanged.?}) catch return;
        const differing_text = std.mem.print(&differing_buf, "{d}", .{etc_differing.?}) catch return;
        const boot_text = std.mem.print(&boot_buf, "{d}", .{boot_artifacts_staged.?}) catch return;
        const segments = [_]mere.ui.Segment{
            .{ .text = "generation ", .kind = .normal },
            .{ .text = "activated", .kind = .success },
            .{ .text = ": ", .kind = .normal },
            .{ .text = gen_text, .kind = .detail },
            .{ .text = " (", .kind = .normal },
            .{ .text = copied_text, .kind = .detail },
            .{ .text = " /etc files copied, ", .kind = .normal },
            .{ .text = unchanged_text, .kind = .detail },
            .{ .text = " unchanged, ", .kind = .normal },
            .{ .text = differing_text, .kind = .detail },
            .{ .text = " differing, ", .kind = .normal },
            .{ .text = boot_text, .kind = .detail },
            .{ .text = " boot artifacts staged; run 'mere etc status')", .kind = .normal },
        };
        emit.resultSegments(ctx, .generation, &segments);
        return;
    }

    const segments = [_]mere.ui.Segment{
        .{ .text = "generation ", .kind = .normal },
        .{ .text = "activated", .kind = .success },
        .{ .text = ": ", .kind = .normal },
        .{ .text = gen_text, .kind = .detail },
    };
    emit.resultSegments(ctx, .generation, &segments);
}

/// Generation command metadata
const generation_meta = command.CommandMeta{
    .name = "generation",
    .description = "Manage generations",
};

/// List subcommand metadata
const list_meta = command.CommandMeta{
    .name = "list",
    .description = "List all generations",
    .result = .generations,
    .flags = &[_]types.Flag{profileFlag("Profile whose generations to list (default: system)")},
};

fn profileFlag(comptime description: []const u8) types.Flag {
    return .{ .name = "profile", .short = 'p', .description = description, .flag_type = .string };
}

const manage_profile_flag = profileFlag("Profile whose generations to manage (default: system)");

/// The named profile `-p/--profile` selects, or null for the system
/// profile.
fn namedProfile(args: *const types.ParsedArgs) ?[]const u8 {
    const name = args.getString("profile") orelse return null;
    if (std.mem.eql(u8, name, "system")) return null;
    return name;
}

/// The directory of the named profile `name`, or an invalid-input result
/// when the name could leave the profiles directory. Caller frees.
pub fn namedProfileDir(ctx: *mere.Context, name: []const u8) MereError!union(enum) { dir: []u8, refused: types.CommandResult } {
    const bad = name.len == 0 or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..") or
        std.mem.findScalar(u8, name, '/') != null or std.mem.findScalar(u8, name, 0) != null;
    if (bad) {
        return .{ .refused = try command.errorResult(ctx, ctx.fail(error.InvalidInput, name, "not a profile name"), null) };
    }
    const dir = std.fs.path.join(ctx.allocator, &.{ ctx.root_path, "mere", "profiles", name }) catch return MereError.OutOfMemory;
    return .{ .dir = dir };
}

fn storeRoot(ctx: *mere.Context) MereError![]u8 {
    return std.fs.path.join(ctx.allocator, &.{ ctx.root_path, "mere", "store" }) catch MereError.OutOfMemory;
}

/// A named profile's generations, as `list -p` shows them.
fn listNamed(ctx: *mere.Context, name: []const u8) MereError!types.CommandResult {
    const profile_dir = switch (try namedProfileDir(ctx, name)) {
        .dir => |dir| dir,
        .refused => |result| return result,
    };
    defer ctx.allocator.free(profile_dir);
    const store_root = try storeRoot(ctx);
    defer ctx.allocator.free(store_root);

    const states = readNamedStates(ctx, store_root, profile_dir) catch |err|
        return try command.errorResult(ctx, err, null);
    defer ctx.allocator.free(states);

    const summaries = try ctx.allocator.alloc(payload.GenerationSummary, states.len);
    errdefer ctx.allocator.free(summaries);
    for (states, summaries) |state, *summary| summary.* = .{
        .number = state.number,
        .current = state.active,
        .rooted = state.rooted,
        .kept = state.kept,
    };
    const owned_name = try ctx.allocator.dupe(u8, name);
    return .{ .success = true, .payload = .{ .generations = .{ .profile = owned_name, .list = summaries } } };
}

/// Read the generations of the named profile at `profile_dir`. A broken
/// reading taken without the store lock may be a change seen midway, so it
/// is read again under the lock when the lock can be taken (§15.3.1).
fn readNamedStates(ctx: *mere.Context, store_root: []const u8, profile_dir: []const u8) ![]profile_layout.GenerationState {
    const io = path.currentIo();
    var dir = profile_layout.openProfile(profile_dir) catch |err| return switch (err) {
        error.FileNotFound => ctx.fail(error.ProfileNotFound, profile_dir, null),
        error.AccessDenied, error.PermissionDenied => ctx.fail(error.PermissionDenied, profile_dir, "failed to open profile directory"),
        else => ctx.failFmt(error.FileSystem, profile_dir, "failed to open profile directory: {s}", .{@errorName(err)}),
    };
    defer dir.close(io);
    const first = try readStatesIn(ctx, store_root, dir, profile_dir);
    if (ctx.store_lock_depth > 0 or hasActive(first)) return first;
    ctx.acquireStoreLock() catch return first;
    defer ctx.releaseStoreLock();
    ctx.allocator.free(first);
    return readStatesIn(ctx, store_root, dir, profile_dir);
}

fn readStatesIn(ctx: *mere.Context, store_root: []const u8, dir: std.Io.Dir, profile_dir: []const u8) ![]profile_layout.GenerationState {
    return profile_layout.generationStates(ctx.allocator, store_root, dir) catch |err|
        ctx.fail(err, profile_dir, "failed to read the profile's generations");
}

/// Whether a listing has an active generation, or has none to have one.
fn hasActive(states: []const profile_layout.GenerationState) bool {
    if (states.len == 0) return true;
    for (states) |state| if (state.active) return true;
    return false;
}

const Action = enum { keep, unkeep, delete };

/// Keep, unkeep or delete a generation of a named profile. Only the
/// profile's owner may (§15.10); no GC root is involved, since a named
/// profile's kept generations are read from its own directory.
fn manageNamed(ctx: *mere.Context, name: []const u8, action: Action, gen_num: u32, note: ?[]const u8) MereError!?types.CommandResult {
    const profile_dir = switch (try namedProfileDir(ctx, name)) {
        .dir => |dir| dir,
        .refused => |result| return result,
    };
    defer ctx.allocator.free(profile_dir);
    const store_root = try storeRoot(ctx);
    defer ctx.allocator.free(store_root);

    if (try command.acquireStoreLockOrResult(ctx)) |result| return result;
    defer ctx.releaseStoreLock();

    var managed = profile_layout.openForManagement(ctx, store_root, profile_dir) catch |err|
        return try command.errorResult(ctx, err, null);
    defer managed.close();
    const done = switch (action) {
        .keep => profile_layout.keepGeneration(ctx, managed, profile_dir, gen_num, note),
        .unkeep => profile_layout.unkeepGeneration(ctx, managed, profile_dir, gen_num),
        .delete => profile_layout.deleteGeneration(ctx, managed, profile_dir, gen_num),
    };
    done catch |err| return try command.errorResult(ctx, err, null);
    return null;
}

/// Switch a named profile's `current` to an existing generation. Only the
/// profile's owner may (§15.10). Unlike the system profile there is no
/// host integration and no GC root to update: a named profile's roots are
/// read from its own directory.
fn activateNamed(ctx: *mere.Context, name: []const u8, gen_num: u32, verify_store: bool) MereError!types.CommandResult {
    const profile_dir = switch (try namedProfileDir(ctx, name)) {
        .dir => |dir| dir,
        .refused => |result| return result,
    };
    defer ctx.allocator.free(profile_dir);

    if (try command.acquireStoreLockOrResult(ctx)) |result| return result;
    defer ctx.releaseStoreLock();

    const changed = switch (try activateNamedLocked(ctx, profile_dir, gen_num, verify_store)) {
        .done => |changed| changed,
        .failed => |result| return result,
    };
    return doneResult(ctx, if (changed) "activated" else "already active", gen_num);
}

/// Activate a named profile's generation; the caller holds the store lock.
/// `done` says whether `current` changed.
pub fn activateNamedLocked(ctx: *mere.Context, profile_dir: []const u8, gen_num: u32, verify_store: bool) MereError!union(enum) { done: bool, failed: types.CommandResult } {
    const store_root = try storeRoot(ctx);
    defer ctx.allocator.free(store_root);
    var managed = profile_layout.openForManagement(ctx, store_root, profile_dir) catch |err|
        return .{ .failed = try command.errorResult(ctx, err, null) };
    defer managed.close();
    const check: profile_layout.ObjectCheck = if (verify_store) .content else .presence;
    const changed = profile_layout.activateGeneration(ctx, managed, store_root, profile_dir, gen_num, check) catch |err|
        return .{ .failed = try command.errorResult(ctx, err, null) };
    return .{ .done = changed };
}

/// Recompute GC-root symlinks for `profile_dir` after a keep/unkeep change.
/// `keepGeneration`/`unkeepGeneration` only touch the `.keep` marker file;
/// without this, a kept generation has no GC root, so `mere store clean`
/// deletes the store objects it references even though the generation
/// directory itself survives pruning.
fn syncGCRoots(ctx: *mere.Context, profile_dir: []const u8) !?types.CommandResult {
    const store_root = std.fs.path.join(ctx.allocator, &.{ ctx.root_path, "mere", "store" }) catch {
        return MereError.OutOfMemory;
    };
    defer ctx.allocator.free(store_root);

    const gc_roots_dir = std.fs.path.join(ctx.allocator, &.{ ctx.root_path, "mere", "gc-roots" }) catch {
        return MereError.OutOfMemory;
    };
    defer ctx.allocator.free(gc_roots_dir);

    gcroots.updateRoots(ctx, store_root, gc_roots_dir, profile_dir, gcroots.DEFAULT_RETENTION_COUNT) catch |err| {
        const msg = switch (err) {
            gcroots.GCRootsError.PermissionDenied => "permission denied updating GC roots",
            else => "failed to update GC roots",
        };
        return try command.errorResult(ctx, err, msg);
    };
    return null;
}

/// Keep subcommand metadata
const keep_meta = command.CommandMeta{
    .name = "keep",
    .description = "Mark a generation as explicitly kept (prevents GC)",
    .args = &[_]types.Arg{
        .{
            .name = "generation",
            .description = "Generation number to keep",
            .required = true,
        },
    },
    .flags = &[_]types.Flag{ .{
        .name = "note",
        .description = "Human-readable note explaining why this generation is kept",
        .flag_type = .string,
    }, manage_profile_flag },
};

/// Unkeep subcommand metadata
const unkeep_meta = command.CommandMeta{
    .name = "unkeep",
    .description = "Remove explicit keep marker from a generation",
    .args = &[_]types.Arg{
        .{
            .name = "generation",
            .description = "Generation number to unkeep",
            .required = true,
        },
    },
    .flags = &[_]types.Flag{manage_profile_flag},
};

/// Delete subcommand metadata
const delete_meta = command.CommandMeta{
    .name = "delete",
    .description = "Delete a generation (cannot delete active generation)",
    .args = &[_]types.Arg{
        .{
            .name = "generation",
            .description = "Generation number to delete",
            .required = true,
        },
    },
    .flags = &[_]types.Flag{manage_profile_flag},
};

/// Activate subcommand metadata
const activate_meta = command.CommandMeta{
    .name = "activate",
    .description = "Activate a specific generation (rollback)",
    .args = &[_]types.Arg{
        .{
            .name = "generation",
            .description = "Generation number to activate",
            .required = true,
        },
    },
    .flags = &[_]types.Flag{
        .{
            .name = "verify-store",
            .description = "Verify store content hashes during activation (slow)",
            .flag_type = .bool,
        },
        profileFlag("Profile whose generation to activate (default: system)"),
    },
};

/// Main generation command handler
fn handleGeneration(ctx: *mere.Context, args: *const types.ParsedArgs) MereError!types.CommandResult {
    _ = ctx;
    _ = args;
    return types.CommandResult{ .success = true };
}

/// List generations handler
pub fn handleList(ctx: *mere.Context, args: *const types.ParsedArgs) MereError!types.CommandResult {
    if (namedProfile(args)) |name| return listNamed(ctx, name);

    const profile_dir = std.fs.path.join(ctx.allocator, &.{ ctx.root_path, "mere", "profiles", "system" }) catch {
        return MereError.OutOfMemory;
    };
    defer ctx.allocator.free(profile_dir);

    const gc_roots_dir = std.fs.path.join(ctx.allocator, &.{ ctx.root_path, "mere", "gc-roots" }) catch {
        return MereError.OutOfMemory;
    };
    defer ctx.allocator.free(gc_roots_dir);

    // Get current generation
    const current = generation_mod.getCurrentGeneration(profile_dir) catch |err| {
        ctx.setDiagnosticContextFmt(profile_dir, "failed to read current generation: {s}", .{@errorName(err)});
        return try command.errorResult(ctx, err, "failed to read current generation");
    };

    const store_root = std.fs.path.join(ctx.allocator, &.{ ctx.root_path, "mere", "store" }) catch {
        return MereError.OutOfMemory;
    };
    defer ctx.allocator.free(store_root);

    // Get all generations
    const all_gens = generation_mod.listGenerations(ctx.allocator, store_root, profile_dir) catch |err| {
        const msg = switch (err) {
            generation_mod.GenerationError.FileSystem => "failed to read generations directory",
            else => "failed to list generations",
        };
        return try command.errorResult(ctx, err, msg);
    };
    defer ctx.allocator.free(all_gens);

    if (all_gens.len == 0) {
        return systemGenerations(ctx, &.{});
    }

    // Get rooted generations from the profile-specific gc roots directory
    const profile_gc_dir = std.fs.path.join(ctx.allocator, &.{ gc_roots_dir, "profiles", "system" }) catch {
        return MereError.OutOfMemory;
    };
    defer ctx.allocator.free(profile_gc_dir);

    const rooted_gens = gcroots.listGenerationRoots(ctx.allocator, profile_gc_dir) catch |err| {
        ctx.withDiagnosticContext(mere.errors.DiagnosticContext.init().withSubject(profile_gc_dir));
        return try command.errorResult(ctx, err, "failed to list generation roots");
    };
    defer ctx.allocator.free(rooted_gens);

    const summaries = try ctx.allocator.alloc(payload.GenerationSummary, all_gens.len);
    for (all_gens, summaries) |gen, *summary| {
        const is_kept = gcroots.isExplicitlyKept(ctx.allocator, profile_dir, gen) catch |err| {
            ctx.allocator.free(summaries);
            ctx.withDiagnosticContext(mere.errors.DiagnosticContext.init().withSubject(profile_dir));
            return try command.errorResult(ctx, err, "failed to inspect generation keep state");
        };
        summary.* = .{
            .number = gen,
            .current = current != null and current.? == gen,
            .rooted = std.mem.findScalar(u32, rooted_gens, gen) != null,
            .kept = is_kept,
        };
    }

    return systemGenerations(ctx, summaries);
}

/// The system profile's listing, taking `summaries`, which the result then
/// owns.
fn systemGenerations(ctx: *mere.Context, summaries: []payload.GenerationSummary) MereError!types.CommandResult {
    errdefer ctx.allocator.free(summaries);
    const name = try ctx.allocator.dupe(u8, "system");
    return .{ .success = true, .payload = .{ .generations = .{ .profile = name, .list = summaries } } };
}

/// Keep generation handler
pub fn handleKeep(ctx: *mere.Context, args: *const types.ParsedArgs) MereError!types.CommandResult {
    if (args.positional.len < 1) {
        return MereError.MissingArgument;
    }

    const gen_str = args.positional[0];
    const gen_num = std.fmt.parseInt(u32, gen_str, 10) catch {
        return types.CommandResult{
            .success = false,
            .exit_code = 2,
            .message = try ctx.allocator.print("invalid generation number: {s}", .{gen_str}),
        };
    };

    const note = args.getString("note");

    if (namedProfile(args)) |name| {
        if (try manageNamed(ctx, name, .keep, gen_num, note)) |failure| return failure;
        return doneResult(ctx, "marked as kept", gen_num);
    }

    if (try command.acquireStoreLockOrResult(ctx)) |result| return result;
    defer ctx.releaseStoreLock();

    const profile_dir = std.fs.path.join(ctx.allocator, &.{ ctx.root_path, "mere", "profiles", "system" }) catch {
        return MereError.OutOfMemory;
    };
    defer ctx.allocator.free(profile_dir);

    gcroots.keepGeneration(ctx, profile_dir, gen_num, note) catch |err| {
        const msg = switch (err) {
            gcroots.GCRootsError.GenerationNotFound => "generation not found",
            gcroots.GCRootsError.PermissionDenied => "permission denied",
            else => "failed to keep generation",
        };
        return try command.errorResult(ctx, err, msg);
    };

    if (try syncGCRoots(ctx, profile_dir)) |result| return result;
    return doneResult(ctx, "marked as kept", gen_num);
}

/// "generation <what>: <N>", as a successful result.
fn doneResult(ctx: *mere.Context, what: []const u8, gen_num: u32) MereError!types.CommandResult {
    var gen_buf: [32]u8 = undefined;
    const gen_text = std.mem.print(&gen_buf, "{d}", .{gen_num}) catch return MereError.OutOfMemory;
    const segments = [_]mere.ui.Segment{
        .{ .text = "generation ", .kind = .normal },
        .{ .text = what, .kind = .success },
        .{ .text = ": ", .kind = .normal },
        .{ .text = gen_text, .kind = .detail },
    };
    return types.CommandResult.createSuccessSegments(ctx.allocator, &segments);
}

/// Unkeep generation handler
pub fn handleUnkeep(ctx: *mere.Context, args: *const types.ParsedArgs) MereError!types.CommandResult {
    if (args.positional.len < 1) {
        return MereError.MissingArgument;
    }

    const gen_str = args.positional[0];
    const gen_num = std.fmt.parseInt(u32, gen_str, 10) catch {
        return types.CommandResult{
            .success = false,
            .exit_code = 2,
            .message = try ctx.allocator.print("invalid generation number: {s}", .{gen_str}),
        };
    };

    if (namedProfile(args)) |name| {
        if (try manageNamed(ctx, name, .unkeep, gen_num, null)) |failure| return failure;
        return doneResult(ctx, "keep marker removed", gen_num);
    }

    if (try command.acquireStoreLockOrResult(ctx)) |result| return result;
    defer ctx.releaseStoreLock();

    const profile_dir = std.fs.path.join(ctx.allocator, &.{ ctx.root_path, "mere", "profiles", "system" }) catch {
        return MereError.OutOfMemory;
    };
    defer ctx.allocator.free(profile_dir);

    gcroots.unkeepGeneration(ctx, profile_dir, gen_num) catch |err| {
        const msg = switch (err) {
            gcroots.GCRootsError.PermissionDenied => "permission denied",
            else => "failed to unkeep generation",
        };
        return try command.errorResult(ctx, err, msg);
    };

    if (try syncGCRoots(ctx, profile_dir)) |result| return result;
    return doneResult(ctx, "keep marker removed", gen_num);
}

/// Delete generation handler
pub fn handleDelete(ctx: *mere.Context, args: *const types.ParsedArgs) MereError!types.CommandResult {
    if (args.positional.len < 1) {
        return MereError.MissingArgument;
    }

    const gen_str = args.positional[0];
    const gen_num = std.fmt.parseInt(u32, gen_str, 10) catch {
        return types.CommandResult{
            .success = false,
            .exit_code = 2,
            .message = try ctx.allocator.print("invalid generation number: {s}", .{gen_str}),
        };
    };

    if (namedProfile(args)) |name| {
        if (try manageNamed(ctx, name, .delete, gen_num, null)) |failure| return failure;
        return doneResult(ctx, "deleted", gen_num);
    }

    if (try command.acquireStoreLockOrResult(ctx)) |result| return result;
    defer ctx.releaseStoreLock();

    const profile_dir = std.fs.path.join(ctx.allocator, &.{ ctx.root_path, "mere", "profiles", "system" }) catch {
        return MereError.OutOfMemory;
    };
    defer ctx.allocator.free(profile_dir);

    const gc_roots_dir = std.fs.path.join(ctx.allocator, &.{ ctx.root_path, "mere", "gc-roots" }) catch {
        return MereError.OutOfMemory;
    };
    defer ctx.allocator.free(gc_roots_dir);

    gcroots.deleteGeneration(ctx, gc_roots_dir, profile_dir, gen_num) catch |err| {
        const msg = switch (err) {
            gcroots.GCRootsError.CannotDeleteActive => "cannot delete the active generation",
            gcroots.GCRootsError.GenerationNotFound => "generation not found",
            gcroots.GCRootsError.PermissionDenied => "permission denied",
            else => "failed to delete generation",
        };
        return try command.errorResult(ctx, err, msg);
    };
    return doneResult(ctx, "deleted", gen_num);
}

/// Activate generation handler (rollback)
pub fn handleActivate(ctx: *mere.Context, args: *const types.ParsedArgs) MereError!types.CommandResult {
    if (args.positional.len < 1) {
        return MereError.MissingArgument;
    }

    const gen_str = args.positional[0];
    const gen_num = std.fmt.parseInt(u32, gen_str, 10) catch {
        return types.CommandResult{
            .success = false,
            .exit_code = 2,
            .message = try ctx.allocator.print("invalid generation number: {s}", .{gen_str}),
        };
    };

    const verify_store = args.getBool("verify-store");
    if (namedProfile(args)) |name| return activateNamed(ctx, name, gen_num, verify_store);

    // Rollback must use the selected init provider just like install/upgrade.
    _ = ctx.getConfig() catch |err| return try command.errorResult(ctx, err, "failed to load configuration");

    if (try command.acquireStoreLockOrResult(ctx)) |result| return result;
    defer ctx.releaseStoreLock();

    const result = switch (try activateSystemLocked(ctx, gen_num, verify_store)) {
        .done => |done| done,
        .failed => |failure| return failure,
    };
    emitGenerationActivationStatus(ctx, gen_num, result.etc_copied, result.etc_skipped, result.etc_differing, result.boot_artifacts_staged);
    return types.CommandResult{ .success = true };
}

/// Activate a system generation, with its host integration; the caller has
/// loaded the configuration and holds the store lock.
pub fn activateSystemLocked(ctx: *mere.Context, gen_num: u32, verify_store: bool) MereError!union(enum) { done: activation.SystemActivationResult, failed: types.CommandResult } {
    const profile_dir = std.fs.path.join(ctx.allocator, &.{ ctx.root_path, "mere", "profiles", "system" }) catch {
        return MereError.OutOfMemory;
    };
    defer ctx.allocator.free(profile_dir);

    // Verify generation exists
    var gen_name_buf: [64]u8 = undefined;
    const gen_name = std.mem.print(&gen_name_buf, "gen-{d}", .{gen_num}) catch {
        return MereError.Internal;
    };

    const gen_path = std.fs.path.join(ctx.allocator, &.{ profile_dir, gen_name }) catch {
        return MereError.OutOfMemory;
    };
    defer ctx.allocator.free(gen_path);

    std.Io.Dir.accessAbsolute(path.currentIo(), gen_path, .{}) catch |err| {
        ctx.withDiagnosticContext(mere.errors.DiagnosticContext.init().withSubject(gen_path));
        if (err == error.FileNotFound) {
            return .{ .failed = try command.errorResult(ctx, activation.ActivationError.GenerationNotFound, "generation not found") };
        }
        return .{ .failed = try command.errorResult(ctx, err, "failed to inspect generation") };
    };

    const result = activation.activateSystemGeneration(
        ctx,
        gen_num,
        if (verify_store) .full_store else .fast,
    );

    if (result.outcome == .not_committed) {
        const failure = result.failure orelse activation.ActivationError.FileSystem;
        const msg = switch (failure) {
            activation.ActivationError.GenerationNotFound => "generation not found",
            activation.ActivationError.FileSystem => "activation did not commit",
            else => "activation did not commit",
        };
        return .{ .failed = try command.errorResult(ctx, failure, msg) };
    }

    if (result.outcome == .committed_needs_repair) {
        const failure = result.failure orelse activation.ActivationError.FileSystem;
        const diagnostic = ctx.getDiagnosticContext();
        if (diagnostic.details == null) {
            ctx.setDiagnosticContext(profile_dir, "generation committed; post-commit maintenance is incomplete; rerun activation to repair");
        }
        return .{ .failed = try command.errorResult(ctx, failure, "generation committed but needs post-commit repair") };
    }
    return .{ .done = result };
}

/// Create the generation command with its subcommands
pub fn createCommand(allocator: std.mem.Allocator) !*command.Command {
    const gen_cmd = try allocator.create(command.Command);
    gen_cmd.* = command.Command.init(allocator, generation_meta, handleGeneration);

    const list_cmd = try allocator.create(command.Command);
    list_cmd.* = command.Command.init(allocator, list_meta, handleList);

    const keep_cmd = try allocator.create(command.Command);
    keep_cmd.* = command.Command.init(allocator, keep_meta, handleKeep);

    const unkeep_cmd = try allocator.create(command.Command);
    unkeep_cmd.* = command.Command.init(allocator, unkeep_meta, handleUnkeep);

    const delete_cmd = try allocator.create(command.Command);
    delete_cmd.* = command.Command.init(allocator, delete_meta, handleDelete);

    const activate_cmd = try allocator.create(command.Command);
    activate_cmd.* = command.Command.init(allocator, activate_meta, handleActivate);

    try gen_cmd.addSubcommand(list_cmd);
    try gen_cmd.addSubcommand(keep_cmd);
    try gen_cmd.addSubcommand(unkeep_cmd);
    try gen_cmd.addSubcommand(delete_cmd);
    try gen_cmd.addSubcommand(activate_cmd);

    return gen_cmd;
}
