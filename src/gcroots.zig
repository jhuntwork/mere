const std = @import("std");
const generation = @import("generation.zig");
const mere = @import("mere.zig");
const errors = @import("errors.zig");
const path_mod = @import("path.zig");
const publish = @import("publish.zig");

const Std = errors.StandardErrors;
pub const GCRootsError = Std.OutOfMemory || Std.FileSystem || Std.PermissionDenied || Std.InvalidInput || error{
    GenerationNotFound,
    CannotDeleteActive,
};

fn mapGCRootFsError(err: anyerror) GCRootsError {
    return switch (err) {
        error.OutOfMemory => GCRootsError.OutOfMemory,
        error.AccessDenied, error.PermissionDenied, error.ReadOnlyFileSystem => GCRootsError.PermissionDenied,
        error.NameTooLong, error.BadPathName, error.InvalidUtf8 => GCRootsError.InvalidInput,
        else => GCRootsError.FileSystem,
    };
}

fn mapGenerationError(err: generation.GenerationError) GCRootsError {
    return switch (err) {
        generation.GenerationError.OutOfMemory => GCRootsError.OutOfMemory,
        generation.GenerationError.PermissionDenied => GCRootsError.PermissionDenied,
        generation.GenerationError.InvalidInput => GCRootsError.InvalidInput,
        else => GCRootsError.FileSystem,
    };
}

/// The GCRootsError for a failed file operation on `subject`, recording what
/// was being done and why it failed.
fn fsFailure(ctx: *mere.Context, err: anyerror, subject: []const u8, comptime doing: []const u8) GCRootsError {
    const failure = mapGCRootFsError(err);
    if (failure == GCRootsError.OutOfMemory) return failure;
    return ctx.failFmt(failure, subject, "failed to " ++ doing ++ " ({s})", .{@errorName(err)});
}

pub const DEFAULT_RETENTION_COUNT: u32 = 2;

pub const KEEP_MARKER = ".keep";
pub const KEEP_NOTE = ".keep.note";

/// Check if a generation has an explicit keep marker.
pub fn isExplicitlyKept(
    ctx: *mere.Context,
    profile_dir: []const u8,
    gen_num: u32,
) GCRootsError!bool {
    const allocator = ctx.allocator;
    const gen_path = generation.getGenerationPath(allocator, profile_dir, gen_num) catch {
        return GCRootsError.OutOfMemory;
    };
    defer allocator.free(gen_path);

    const keep_path = std.fs.path.join(allocator, &.{ gen_path, KEEP_MARKER }) catch {
        return GCRootsError.OutOfMemory;
    };
    defer allocator.free(keep_path);

    std.Io.Dir.accessAbsolute(path_mod.currentIo(), keep_path, .{}) catch |err| {
        return switch (err) {
            error.FileNotFound => false,
            else => fsFailure(ctx, err, keep_path, "look for a keep marker"),
        };
    };
    return true;
}

/// Mark a generation as explicitly kept. The public operation owns the
/// process-wide store lock; `keepGenerationLocked` is used after that lock is
/// already held.
pub fn keepGeneration(
    ctx: *mere.Context,
    profile_dir: []const u8,
    gen_num: u32,
    note: ?[]const u8,
) GCRootsError!void {
    try ctx.acquireStoreLockForMutation();
    defer ctx.releaseStoreLock();
    return keepGenerationLocked(ctx, profile_dir, gen_num, note);
}

fn keepGenerationLocked(
    ctx: *mere.Context,
    profile_dir: []const u8,
    gen_num: u32,
    note: ?[]const u8,
) GCRootsError!void {
    const allocator = ctx.allocator;
    const gen_path = generation.getGenerationPath(allocator, profile_dir, gen_num) catch {
        return GCRootsError.OutOfMemory;
    };
    defer allocator.free(gen_path);

    std.Io.Dir.accessAbsolute(path_mod.currentIo(), gen_path, .{}) catch |err| {
        return switch (err) {
            error.FileNotFound => ctx.fail(GCRootsError.GenerationNotFound, gen_path, "the generation does not exist"),
            else => fsFailure(ctx, err, gen_path, "open the generation"),
        };
    };

    const keep_path = std.fs.path.join(allocator, &.{ gen_path, KEEP_MARKER }) catch {
        return GCRootsError.OutOfMemory;
    };
    defer allocator.free(keep_path);

    var file = std.Io.Dir.createFileAbsolute(path_mod.currentIo(), keep_path, .{}) catch |err| return fsFailure(ctx, err, keep_path, "create the keep marker");
    file.close(path_mod.currentIo());

    if (note) |n| {
        const note_path = std.fs.path.join(allocator, &.{ gen_path, KEEP_NOTE }) catch {
            return GCRootsError.OutOfMemory;
        };
        defer allocator.free(note_path);

        ctx.ignore(writeKeepNote(note_path, n), "writing the note of a kept generation, which stays kept");
    }
}

fn writeKeepNote(note_path: []const u8, note: []const u8) !void {
    const io = path_mod.currentIo();
    var note_file = try std.Io.Dir.createFileAbsolute(io, note_path, .{});
    defer note_file.close(io);
    try note_file.writeStreamingAll(io, note);
}

/// Remove explicit keep marker from a generation.
pub fn unkeepGeneration(
    ctx: *mere.Context,
    profile_dir: []const u8,
    gen_num: u32,
) GCRootsError!void {
    try ctx.acquireStoreLockForMutation();
    defer ctx.releaseStoreLock();
    return unkeepGenerationLocked(ctx, profile_dir, gen_num);
}

fn unkeepGenerationLocked(
    ctx: *mere.Context,
    profile_dir: []const u8,
    gen_num: u32,
) GCRootsError!void {
    const allocator = ctx.allocator;
    const gen_path = generation.getGenerationPath(allocator, profile_dir, gen_num) catch {
        return GCRootsError.OutOfMemory;
    };
    defer allocator.free(gen_path);

    const keep_path = std.fs.path.join(allocator, &.{ gen_path, KEEP_MARKER }) catch {
        return GCRootsError.OutOfMemory;
    };
    defer allocator.free(keep_path);

    // Before the marker goes, so that running out of memory cannot leave its
    // note behind.
    const note_path = std.fs.path.join(allocator, &.{ gen_path, KEEP_NOTE }) catch {
        return GCRootsError.OutOfMemory;
    };
    defer allocator.free(note_path);

    std.Io.Dir.deleteFileAbsolute(path_mod.currentIo(), keep_path) catch |err| {
        switch (err) {
            error.FileNotFound => {},
            else => return fsFailure(ctx, err, keep_path, "remove the keep marker"),
        }
    };

    ctx.ignore(deleteKeepNote(note_path), "removing the note of a generation no longer kept");
}

fn deleteKeepNote(note_path: []const u8) !void {
    std.Io.Dir.deleteFileAbsolute(path_mod.currentIo(), note_path) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
}

/// Determine which generations should be kept according to retention policy.
///
/// Returns a list of generation numbers that should have GC roots.
/// Caller owns returned slice.
pub fn getKeptGenerations(
    ctx: *mere.Context,
    store_root: []const u8,
    profile_dir: []const u8,
    retention_count: u32,
) GCRootsError![]u32 {
    const allocator = ctx.allocator;
    const all_gens = generation.listGenerations(ctx, store_root, profile_dir) catch |err| {
        return switch (err) {
            generation.GenerationError.OutOfMemory => GCRootsError.OutOfMemory,
            else => ctx.remap(err, mapGenerationError(err)),
        };
    };
    defer allocator.free(all_gens);

    if (all_gens.len == 0) {
        return allocator.alloc(u32, 0) catch {
            return GCRootsError.OutOfMemory;
        };
    }

    var kept: std.ArrayList(u32) = .empty;
    errdefer kept.deinit(allocator);

    const start_idx = if (all_gens.len > retention_count)
        all_gens.len - retention_count
    else
        0;

    for (all_gens[start_idx..]) |gen| {
        kept.append(allocator, gen) catch {
            return GCRootsError.OutOfMemory;
        };
    }

    for (all_gens[0..start_idx]) |gen| {
        if (try isExplicitlyKept(ctx, profile_dir, gen)) {
            kept.append(allocator, gen) catch {
                return GCRootsError.OutOfMemory;
            };
        }
    }

    return kept.toOwnedSlice(allocator) catch {
        return GCRootsError.OutOfMemory;
    };
}

/// Update profile GC roots. The public operation acquires the process-wide
/// store lock; the locked implementation is used after that lock is held.
pub fn updateRoots(
    ctx: *mere.Context,
    store_root: []const u8,
    gc_roots_dir: []const u8,
    profile_dir: []const u8,
    retention_count: u32,
) GCRootsError!void {
    try ctx.acquireStoreLockForMutation();
    defer ctx.releaseStoreLock();
    return updateRootsLocked(ctx, store_root, gc_roots_dir, profile_dir, retention_count);
}

fn updateRootsLocked(
    ctx: *mere.Context,
    store_root: []const u8,
    gc_roots_dir: []const u8,
    profile_dir: []const u8,
    retention_count: u32,
) GCRootsError!void {
    const allocator = ctx.allocator;
    const profile_name = extractProfileName(profile_dir);

    const profile_gc_dir = std.fs.path.join(allocator, &.{ gc_roots_dir, "profiles", profile_name }) catch {
        return GCRootsError.OutOfMemory;
    };
    defer allocator.free(profile_gc_dir);

    const state = try buildRootUpdateState(ctx, store_root, profile_gc_dir, profile_dir, retention_count);
    defer {
        allocator.free(state.kept_gens);
        allocator.free(state.all_gens);
    }

    try ensureRequiredRoots(ctx, profile_gc_dir, profile_dir, state.kept_gens);
    try pruneObsoleteRoots(ctx, profile_gc_dir, state.all_gens, state.kept_gens);
}

/// Ensure all required roots for a profile exist. The public operation
/// acquires the process-wide store lock.
pub fn ensureRequiredRootsForProfile(
    ctx: *mere.Context,
    store_root: []const u8,
    gc_roots_dir: []const u8,
    profile_dir: []const u8,
    retention_count: u32,
) GCRootsError!void {
    try ctx.acquireStoreLockForMutation();
    defer ctx.releaseStoreLock();
    return ensureRequiredRootsForProfileLocked(ctx, store_root, gc_roots_dir, profile_dir, retention_count);
}

fn ensureRequiredRootsForProfileLocked(
    ctx: *mere.Context,
    store_root: []const u8,
    gc_roots_dir: []const u8,
    profile_dir: []const u8,
    retention_count: u32,
) GCRootsError!void {
    const allocator = ctx.allocator;
    const profile_name = extractProfileName(profile_dir);
    const profile_gc_dir = std.fs.path.join(allocator, &.{ gc_roots_dir, "profiles", profile_name }) catch {
        return GCRootsError.OutOfMemory;
    };
    defer allocator.free(profile_gc_dir);

    const state = try buildRootUpdateState(ctx, store_root, profile_gc_dir, profile_dir, retention_count);
    defer {
        allocator.free(state.kept_gens);
        allocator.free(state.all_gens);
    }

    try ensureRequiredRoots(ctx, profile_gc_dir, profile_dir, state.kept_gens);
}

/// Remove obsolete roots for a profile. The public operation acquires the
/// process-wide store lock.
pub fn pruneObsoleteRootsForProfile(
    ctx: *mere.Context,
    store_root: []const u8,
    gc_roots_dir: []const u8,
    profile_dir: []const u8,
    retention_count: u32,
) GCRootsError!void {
    try ctx.acquireStoreLockForMutation();
    defer ctx.releaseStoreLock();
    return pruneObsoleteRootsForProfileLocked(ctx, store_root, gc_roots_dir, profile_dir, retention_count);
}

fn pruneObsoleteRootsForProfileLocked(
    ctx: *mere.Context,
    store_root: []const u8,
    gc_roots_dir: []const u8,
    profile_dir: []const u8,
    retention_count: u32,
) GCRootsError!void {
    const allocator = ctx.allocator;
    const profile_name = extractProfileName(profile_dir);
    const profile_gc_dir = std.fs.path.join(allocator, &.{ gc_roots_dir, "profiles", profile_name }) catch {
        return GCRootsError.OutOfMemory;
    };
    defer allocator.free(profile_gc_dir);

    const state = try buildRootUpdateState(ctx, store_root, profile_gc_dir, profile_dir, retention_count);
    defer {
        allocator.free(state.kept_gens);
        allocator.free(state.all_gens);
    }

    try pruneObsoleteRoots(ctx, profile_gc_dir, state.all_gens, state.kept_gens);
}

const RootUpdateState = struct {
    kept_gens: []u32,
    all_gens: []u32,
};

fn buildRootUpdateState(
    ctx: *mere.Context,
    store_root: []const u8,
    profile_gc_dir: []const u8,
    profile_dir: []const u8,
    retention_count: u32,
) GCRootsError!RootUpdateState {
    const allocator = ctx.allocator;
    var profile_gc_dir_handle = path_mod.makePathAndOpenDir(profile_gc_dir) catch |err| return fsFailure(ctx, err, profile_gc_dir, "create the GC root directory");
    profile_gc_dir_handle.close(path_mod.currentIo());

    const kept_gens = try getKeptGenerations(ctx, store_root, profile_dir, retention_count);
    errdefer allocator.free(kept_gens);

    const all_gens = generation.listGenerations(ctx, store_root, profile_dir) catch |err| {
        return switch (err) {
            generation.GenerationError.OutOfMemory => GCRootsError.OutOfMemory,
            else => ctx.remap(err, mapGenerationError(err)),
        };
    };
    errdefer allocator.free(all_gens);

    return .{
        .kept_gens = kept_gens,
        .all_gens = all_gens,
    };
}

fn ensureRequiredRoots(
    ctx: *mere.Context,
    profile_gc_dir: []const u8,
    profile_dir: []const u8,
    kept_gens: []const u32,
) GCRootsError!void {
    try updateCurrentRoot(ctx, profile_gc_dir, profile_dir);

    for (kept_gens) |gen| {
        try ensureGenerationRoot(ctx, profile_gc_dir, profile_dir, gen);
    }
}

fn pruneObsoleteRoots(
    ctx: *mere.Context,
    profile_gc_dir: []const u8,
    all_gens: []const u32,
    kept_gens: []const u32,
) GCRootsError!void {
    for (all_gens) |gen| {
        var is_kept = false;
        for (kept_gens) |kept| {
            if (gen == kept) {
                is_kept = true;
                break;
            }
        }
        if (!is_kept) {
            try removeGenerationRoot(ctx, profile_gc_dir, gen);
        }
    }
}

fn extractProfileName(profile_dir: []const u8) []const u8 {
    // Find last path separator
    var i = profile_dir.len;
    while (i > 0) {
        i -= 1;
        if (profile_dir[i] == '/' or profile_dir[i] == '\\') {
            return profile_dir[i + 1 ..];
        }
    }
    // No separator found, return whole string
    return profile_dir;
}

/// Recreate only the current-generation GC root without inspecting store
/// contents. Recovery uses this before validating a generation so the active
/// pointer is protected from GC even when the store is damaged.
/// Recreate the current-generation root. The public operation acquires the
/// process-wide store lock.
pub fn ensureCurrentRootForProfile(
    ctx: *mere.Context,
    gc_roots_dir: []const u8,
    profile_dir: []const u8,
) GCRootsError!void {
    try ctx.acquireStoreLockForMutation();
    defer ctx.releaseStoreLock();
    return ensureCurrentRootForProfileLocked(ctx, gc_roots_dir, profile_dir);
}

fn ensureCurrentRootForProfileLocked(
    ctx: *mere.Context,
    gc_roots_dir: []const u8,
    profile_dir: []const u8,
) GCRootsError!void {
    const allocator = ctx.allocator;
    const profile_gc_dir = std.fs.path.join(allocator, &.{ gc_roots_dir, "profiles", extractProfileName(profile_dir) }) catch {
        return GCRootsError.OutOfMemory;
    };
    defer allocator.free(profile_gc_dir);

    var profile_gc_dir_handle = path_mod.makePathAndOpenDir(profile_gc_dir) catch |err| return fsFailure(ctx, err, profile_gc_dir, "create the GC root directory");
    profile_gc_dir_handle.close(path_mod.currentIo());
    try updateCurrentRoot(ctx, profile_gc_dir, profile_dir);
}

/// Update the current root symlink.
/// Creates symlink at <profile_gc_dir>/current -> <profile_dir>/current
fn updateCurrentRoot(
    ctx: *mere.Context,
    profile_gc_dir: []const u8,
    profile_dir: []const u8,
) GCRootsError!void {
    const allocator = ctx.allocator;
    const root_path = std.fs.path.join(allocator, &.{ profile_gc_dir, "current" }) catch {
        return GCRootsError.OutOfMemory;
    };
    defer allocator.free(root_path);

    const target = std.fs.path.join(allocator, &.{ profile_dir, "current" }) catch {
        return GCRootsError.OutOfMemory;
    };
    defer allocator.free(target);

    var parent = publish.openParent(root_path) catch |err| return fsFailure(ctx, err, root_path, "open the directory of the GC root");
    defer parent.close();
    publish.replaceSymlink(ctx, parent.dir, target, parent.name, .{}) catch |err| return fsFailure(ctx, err, root_path, "write the GC root");
}

/// Ensure a generation has a root symlink.
/// Creates symlink at <profile_gc_dir>/kept/gen-N -> <profile_dir>/gen-N
fn ensureGenerationRoot(
    ctx: *mere.Context,
    profile_gc_dir: []const u8,
    profile_dir: []const u8,
    gen_num: u32,
) GCRootsError!void {
    const allocator = ctx.allocator;
    // Ensure kept/ subdirectory exists
    const kept_dir = std.fs.path.join(allocator, &.{ profile_gc_dir, "kept" }) catch {
        return GCRootsError.OutOfMemory;
    };
    defer allocator.free(kept_dir);

    var kept_dir_handle = path_mod.makePathAndOpenDir(kept_dir) catch |err| return fsFailure(ctx, err, kept_dir, "create the GC root directory");
    defer kept_dir_handle.close(path_mod.currentIo());

    const root_name = generation.formatGenerationName(allocator, gen_num) catch {
        return GCRootsError.OutOfMemory;
    };
    defer allocator.free(root_name);

    const target = generation.getGenerationPath(allocator, profile_dir, gen_num) catch {
        return GCRootsError.OutOfMemory;
    };
    defer allocator.free(target);

    // Replace even an already-correct link so a retry also persists it.
    publish.replaceSymlink(ctx, kept_dir_handle, target, root_name, .{}) catch |err| return fsFailure(ctx, err, target, "write the GC root of the generation");
}

test "gcroots publication failures retain visible links and retries sync correct targets" {
    const faults = @import("fault_injection.zig");
    defer faults.clearForTest();
    var ctx = mere.Context.init(std.testing.allocator, "/");
    defer ctx.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(path_mod.currentIo(), &buffer);
    const base = buffer[0..len];
    const allocator = std.testing.allocator;
    const old_profile = try std.fs.path.join(allocator, &.{ base, "old" });
    defer allocator.free(old_profile);
    const new_profile = try std.fs.path.join(allocator, &.{ base, "new" });
    defer allocator.free(new_profile);
    const current = try std.fs.path.join(allocator, &.{ base, "current" });
    defer allocator.free(current);
    const kept = try std.fs.path.join(allocator, &.{ base, "kept", "gen-1" });
    defer allocator.free(kept);

    for ([_]bool{ false, true }) |is_kept| {
        if (is_kept) {
            try ensureGenerationRoot(&ctx, base, old_profile, 1);
        } else {
            try updateCurrentRoot(&ctx, base, old_profile);
        }
        const root = if (is_kept) kept else current;
        const old_target = try std.fs.path.join(allocator, &.{ old_profile, if (is_kept) "gen-1" else "current" });
        defer allocator.free(old_target);
        const new_target = try std.fs.path.join(allocator, &.{ new_profile, if (is_kept) "gen-1" else "current" });
        defer allocator.free(new_target);

        faults.setForTest(.publish_symlink_before_rename, .fail);
        try std.testing.expectError(GCRootsError.FileSystem, if (is_kept)
            ensureGenerationRoot(&ctx, base, new_profile, 1)
        else
            updateCurrentRoot(&ctx, base, new_profile));
        var link_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const old_len = try std.Io.Dir.readLinkAbsolute(path_mod.currentIo(), root, &link_buffer);
        try std.testing.expectEqualStrings(old_target, link_buffer[0..old_len]);

        faults.setForTest(.publish_symlink_after_rename, .fail);
        try std.testing.expectError(GCRootsError.FileSystem, if (is_kept)
            ensureGenerationRoot(&ctx, base, new_profile, 1)
        else
            updateCurrentRoot(&ctx, base, new_profile));
        const new_len = try std.Io.Dir.readLinkAbsolute(path_mod.currentIo(), root, &link_buffer);
        try std.testing.expectEqualStrings(new_target, link_buffer[0..new_len]);

        publish.failNextDirectorySyncForTest();
        try std.testing.expectError(GCRootsError.FileSystem, if (is_kept)
            ensureGenerationRoot(&ctx, base, new_profile, 1)
        else
            updateCurrentRoot(&ctx, base, new_profile));
        if (is_kept) {
            try ensureGenerationRoot(&ctx, base, new_profile, 1);
        } else {
            try updateCurrentRoot(&ctx, base, new_profile);
        }
        const retried_len = try std.Io.Dir.readLinkAbsolute(path_mod.currentIo(), root, &link_buffer);
        try std.testing.expectEqualStrings(new_target, link_buffer[0..retried_len]);
    }
}

/// Remove a generation root symlink (if it exists).
/// Removes symlink at <profile_gc_dir>/kept/gen-N
fn removeGenerationRoot(
    ctx: *mere.Context,
    profile_gc_dir: []const u8,
    gen_num: u32,
) GCRootsError!void {
    const allocator = ctx.allocator;
    const kept_dir = std.fs.path.join(allocator, &.{ profile_gc_dir, "kept" }) catch {
        return GCRootsError.OutOfMemory;
    };
    defer allocator.free(kept_dir);

    const root_name = generation.formatGenerationName(allocator, gen_num) catch {
        return GCRootsError.OutOfMemory;
    };
    defer allocator.free(root_name);

    const root_path = std.fs.path.join(allocator, &.{ kept_dir, root_name }) catch {
        return GCRootsError.OutOfMemory;
    };
    defer allocator.free(root_path);

    std.Io.Dir.deleteFileAbsolute(path_mod.currentIo(), root_path) catch |err| {
        switch (err) {
            error.FileNotFound => {}, // OK
            else => return fsFailure(ctx, err, root_path, "remove the GC root"),
        }
    };
}

/// Delete a generation and its root.
///
/// Fails if trying to delete the active generation.
/// Delete an inactive generation and its GC root. The public operation
/// acquires the process-wide store lock.
pub fn deleteGeneration(
    ctx: *mere.Context,
    gc_roots_dir: []const u8,
    profile_dir: []const u8,
    gen_num: u32,
) GCRootsError!void {
    try ctx.acquireStoreLockForMutation();
    defer ctx.releaseStoreLock();
    return deleteGenerationLocked(ctx, gc_roots_dir, profile_dir, gen_num);
}

fn deleteGenerationLocked(
    ctx: *mere.Context,
    gc_roots_dir: []const u8,
    profile_dir: []const u8,
    gen_num: u32,
) GCRootsError!void {
    // Check if this is the active generation
    const current = generation.getCurrentGeneration(ctx, profile_dir) catch |err| {
        return switch (err) {
            generation.GenerationError.OutOfMemory => GCRootsError.OutOfMemory,
            else => ctx.remap(err, mapGenerationError(err)),
        };
    };

    if (current != null and current.? == gen_num) {
        return ctx.failFmt(GCRootsError.CannotDeleteActive, profile_dir, "gen-{d} is the profile's current generation", .{gen_num});
    }

    // Extract profile name and build profile_gc_dir
    const profile_name = extractProfileName(profile_dir);
    const profile_gc_dir = std.fs.path.join(ctx.allocator, &.{ gc_roots_dir, "profiles", profile_name }) catch {
        return GCRootsError.OutOfMemory;
    };
    defer ctx.allocator.free(profile_gc_dir);

    // Remove the root symlink first
    try removeGenerationRoot(ctx, profile_gc_dir, gen_num);

    // Remove the generation directory
    const gen_path = generation.getGenerationPath(ctx.allocator, profile_dir, gen_num) catch {
        return GCRootsError.OutOfMemory;
    };
    defer ctx.allocator.free(gen_path);

    std.Io.Dir.cwd().deleteTree(path_mod.currentIo(), gen_path) catch |err| return fsFailure(ctx, err, gen_path, "delete the generation");
}

/// List all generation roots (symlinks named gen-N in profile_gc_dir/kept/).
pub fn listGenerationRoots(
    ctx: *mere.Context,
    profile_gc_dir: []const u8,
) GCRootsError![]u32 {
    const allocator = ctx.allocator;
    const kept_dir = std.fs.path.join(allocator, &.{ profile_gc_dir, "kept" }) catch {
        return GCRootsError.OutOfMemory;
    };
    defer allocator.free(kept_dir);

    var dir = std.Io.Dir.openDirAbsolute(path_mod.currentIo(), kept_dir, .{ .iterate = true }) catch |err| {
        return switch (err) {
            error.FileNotFound => allocator.alloc(u32, 0) catch return GCRootsError.OutOfMemory,
            else => fsFailure(ctx, err, kept_dir, "open the GC roots"),
        };
    };
    defer dir.close(path_mod.currentIo());

    var roots: std.ArrayList(u32) = .empty;
    errdefer roots.deinit(allocator);

    var iter = dir.iterate();
    while (true) {
        const entry = iter.next(path_mod.currentIo()) catch |err| return fsFailure(ctx, err, kept_dir, "list the GC roots");
        if (entry == null) break;
        const e = entry.?;

        if (e.kind == .sym_link) {
            // Parse gen-N format
            if (generation.parseGenerationNumber(e.name)) |num| {
                roots.append(allocator, num) catch {
                    return GCRootsError.OutOfMemory;
                };
            }
        }
    }

    const items = roots.toOwnedSlice(allocator) catch {
        return GCRootsError.OutOfMemory;
    };
    std.mem.sort(u32, items, {}, std.sort.asc(u32));

    return items;
}

test "gcroots mapGCRootFsError preserves actionable classes" {
    try std.testing.expectEqual(GCRootsError.PermissionDenied, mapGCRootFsError(error.AccessDenied));
    try std.testing.expectEqual(GCRootsError.PermissionDenied, mapGCRootFsError(error.PermissionDenied));
    try std.testing.expectEqual(GCRootsError.PermissionDenied, mapGCRootFsError(error.ReadOnlyFileSystem));
    try std.testing.expectEqual(GCRootsError.OutOfMemory, mapGCRootFsError(error.OutOfMemory));
    try std.testing.expectEqual(GCRootsError.InvalidInput, mapGCRootFsError(error.BadPathName));
    try std.testing.expectEqual(GCRootsError.FileSystem, mapGCRootFsError(error.InputOutput));
}

test "gcroots mapGenerationError preserves actionable classes" {
    try std.testing.expectEqual(
        GCRootsError.PermissionDenied,
        mapGenerationError(generation.GenerationError.PermissionDenied),
    );
    try std.testing.expectEqual(
        GCRootsError.OutOfMemory,
        mapGenerationError(generation.GenerationError.OutOfMemory),
    );
    try std.testing.expectEqual(
        GCRootsError.InvalidInput,
        mapGenerationError(generation.GenerationError.InvalidInput),
    );
    try std.testing.expectEqual(
        GCRootsError.FileSystem,
        mapGenerationError(generation.GenerationError.InvalidManifest),
    );
}

// Tests

// Spec #12: .keep marker detection
test "isExplicitlyKept returns false when no marker" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const allocator = test_env.ctx.allocator;

    // Create profile directory with a generation
    const profile_dir = try std.fs.path.join(allocator, &.{ test_env.path, "profiles", "system" });
    defer allocator.free(profile_dir);

    const gen_path = try std.fs.path.join(allocator, &.{ profile_dir, "gen-1" });
    defer allocator.free(gen_path);
    var gen_dir = try path_mod.makePathAndOpenDir(gen_path);
    gen_dir.close(path_mod.currentIo());
    var manifest = generation.GenerationManifest.init(allocator, 1);
    defer manifest.deinit();
    try generation.writeManifest(&test_env.ctx, gen_path, &manifest);

    const kept = try isExplicitlyKept(&test_env.ctx, profile_dir, 1);
    try std.testing.expect(!kept);
}

// Spec #12: .keep marker creation
test "keepGeneration creates marker" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const allocator = test_env.ctx.allocator;

    const profile_dir = try std.fs.path.join(allocator, &.{ test_env.path, "profiles", "system" });
    defer allocator.free(profile_dir);

    const gen_path = try std.fs.path.join(allocator, &.{ profile_dir, "gen-1" });
    defer allocator.free(gen_path);
    var gen_dir = try path_mod.makePathAndOpenDir(gen_path);
    gen_dir.close(path_mod.currentIo());

    // Keep with a note
    try keepGeneration(&test_env.ctx, profile_dir, 1, "Important release");

    // Verify marker exists
    try std.testing.expect(try isExplicitlyKept(&test_env.ctx, profile_dir, 1));

    // Verify note exists
    const note_path = try std.fs.path.join(allocator, &.{ gen_path, KEEP_NOTE });
    defer allocator.free(note_path);
    std.Io.Dir.accessAbsolute(path_mod.currentIo(), note_path, .{}) catch {
        return error.TestUnexpectedResult;
    };
}

// Spec #12: .keep marker removal
test "unkeepGeneration removes marker" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const allocator = test_env.ctx.allocator;

    const profile_dir = try std.fs.path.join(allocator, &.{ test_env.path, "profiles", "system" });
    defer allocator.free(profile_dir);

    const gen_path = try std.fs.path.join(allocator, &.{ profile_dir, "gen-1" });
    defer allocator.free(gen_path);
    var gen_dir = try path_mod.makePathAndOpenDir(gen_path);
    gen_dir.close(path_mod.currentIo());

    try keepGeneration(&test_env.ctx, profile_dir, 1, null);
    try std.testing.expect(try isExplicitlyKept(&test_env.ctx, profile_dir, 1));

    try unkeepGeneration(&test_env.ctx, profile_dir, 1);
    try std.testing.expect(!try isExplicitlyKept(&test_env.ctx, profile_dir, 1));
}

// Spec #12: Retention policy - last K generations kept
test "getKeptGenerations returns last K generations" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const allocator = test_env.ctx.allocator;

    const profile_dir = try std.fs.path.join(allocator, &.{ test_env.path, "profiles", "system" });
    defer allocator.free(profile_dir);
    var profile_dir_handle = try path_mod.makePathAndOpenDir(profile_dir);
    profile_dir_handle.close(path_mod.currentIo());

    // Create generations 1-5
    for ([_]u32{ 1, 2, 3, 4, 5 }) |n| {
        const gen_path = try allocator.print("{s}/gen-{d}", .{ profile_dir, n });
        defer allocator.free(gen_path);
        var gen_dir = try path_mod.makePathAndOpenDir(gen_path);
        gen_dir.close(path_mod.currentIo());
        var manifest = generation.GenerationManifest.init(allocator, n);
        defer manifest.deinit();
        try generation.writeManifest(&test_env.ctx, gen_path, &manifest);
    }

    // With retention_count=2, should keep 4 and 5
    const kept = try getKeptGenerations(&test_env.ctx, "/unused", profile_dir, 2);
    defer allocator.free(kept);

    try std.testing.expectEqual(@as(usize, 2), kept.len);
    try std.testing.expect(kept[0] == 4 or kept[0] == 5);
    try std.testing.expect(kept[1] == 4 or kept[1] == 5);
}

// Spec #12: Retention policy includes explicitly kept generations
test "getKeptGenerations includes explicitly kept" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const allocator = test_env.ctx.allocator;

    const profile_dir = try std.fs.path.join(allocator, &.{ test_env.path, "profiles", "system" });
    defer allocator.free(profile_dir);
    var profile_dir_handle = try path_mod.makePathAndOpenDir(profile_dir);
    profile_dir_handle.close(path_mod.currentIo());

    // Create generations 1-5
    for ([_]u32{ 1, 2, 3, 4, 5 }) |n| {
        const gen_path = try allocator.print("{s}/gen-{d}", .{ profile_dir, n });
        defer allocator.free(gen_path);
        var gen_dir = try path_mod.makePathAndOpenDir(gen_path);
        gen_dir.close(path_mod.currentIo());
        var manifest = generation.GenerationManifest.init(allocator, n);
        defer manifest.deinit();
        try generation.writeManifest(&test_env.ctx, gen_path, &manifest);
    }

    // Explicitly keep generation 1
    try keepGeneration(&test_env.ctx, profile_dir, 1, null);

    // With retention_count=2, should keep 1 (explicit), 4, and 5 (recent)
    const kept = try getKeptGenerations(&test_env.ctx, "/unused", profile_dir, 2);
    defer allocator.free(kept);

    try std.testing.expectEqual(@as(usize, 3), kept.len);
}

// Spec #12: GC root symlink management
test "updateRoots creates correct symlinks" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const allocator = test_env.ctx.allocator;

    const profile_dir = try std.fs.path.join(allocator, &.{ test_env.path, "profiles", "system" });
    defer allocator.free(profile_dir);
    var profile_dir_handle = try path_mod.makePathAndOpenDir(profile_dir);
    profile_dir_handle.close(path_mod.currentIo());

    const gc_roots_dir = try std.fs.path.join(allocator, &.{ test_env.path, "gc-roots" });
    defer allocator.free(gc_roots_dir);

    // Create generations 1-3
    for ([_]u32{ 1, 2, 3 }) |n| {
        const gen_path = try allocator.print("{s}/gen-{d}", .{ profile_dir, n });
        defer allocator.free(gen_path);
        var gen_dir = try path_mod.makePathAndOpenDir(gen_path);
        gen_dir.close(path_mod.currentIo());
        var manifest = generation.GenerationManifest.init(allocator, n);
        defer manifest.deinit();
        try generation.writeManifest(&test_env.ctx, gen_path, &manifest);
    }

    // Create current symlink in profile (simulating activation)
    var profile_handle = try std.Io.Dir.openDirAbsolute(path_mod.currentIo(), profile_dir, .{});
    defer profile_handle.close(path_mod.currentIo());
    profile_handle.symLink(path_mod.currentIo(), "gen-3", "current", .{}) catch {};

    // Update roots with retention_count=2
    try updateRoots(&test_env.ctx, "/unused", gc_roots_dir, profile_dir, 2);

    // Check roots exist in the nested structure (profiles/system/kept/)
    const profile_gc_dir = try std.fs.path.join(allocator, &.{ gc_roots_dir, "profiles", "system" });
    defer allocator.free(profile_gc_dir);

    const roots = try listGenerationRoots(&test_env.ctx, profile_gc_dir);
    defer allocator.free(roots);

    // Should have gen-2 and gen-3 (last 2)
    try std.testing.expectEqual(@as(usize, 2), roots.len);

    // Check current root exists at profiles/system/current
    const current_root = try std.fs.path.join(allocator, &.{ profile_gc_dir, "current" });
    defer allocator.free(current_root);
    std.Io.Dir.accessAbsolute(path_mod.currentIo(), current_root, .{}) catch {
        return error.TestUnexpectedResult;
    };
}

// Spec #12: Generation deletion removes directory and GC root
test "deleteGeneration removes directory and root" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const allocator = test_env.ctx.allocator;

    const profile_dir = try std.fs.path.join(allocator, &.{ test_env.path, "profiles", "system" });
    defer allocator.free(profile_dir);
    var profile_dir_handle = try path_mod.makePathAndOpenDir(profile_dir);
    profile_dir_handle.close(path_mod.currentIo());

    const gc_roots_dir = try std.fs.path.join(allocator, &.{ test_env.path, "gc-roots" });
    defer allocator.free(gc_roots_dir);
    var gc_roots_dir_handle = try path_mod.makePathAndOpenDir(gc_roots_dir);
    gc_roots_dir_handle.close(path_mod.currentIo());

    // Create generations 1 and 2
    for ([_]u32{ 1, 2 }) |n| {
        const gen_path = try allocator.print("{s}/gen-{d}", .{ profile_dir, n });
        defer allocator.free(gen_path);
        var gen_dir = try path_mod.makePathAndOpenDir(gen_path);
        gen_dir.close(path_mod.currentIo());
        var manifest = generation.GenerationManifest.init(allocator, n);
        defer manifest.deinit();
        try generation.writeManifest(&test_env.ctx, gen_path, &manifest);
    }

    // Activate generation 2
    var profile_handle = try std.Io.Dir.openDirAbsolute(path_mod.currentIo(), profile_dir, .{});
    defer profile_handle.close(path_mod.currentIo());
    profile_handle.symLink(path_mod.currentIo(), "gen-2", "current", .{}) catch {};

    // Create root for generation 1 using the profile-specific gc dir
    const profile_gc_dir = try std.fs.path.join(allocator, &.{ gc_roots_dir, "profiles", "system" });
    defer allocator.free(profile_gc_dir);
    try ensureGenerationRoot(&test_env.ctx, profile_gc_dir, profile_dir, 1);

    // Delete generation 1 (not active)
    try deleteGeneration(&test_env.ctx, gc_roots_dir, profile_dir, 1);

    // Verify directory is gone
    const gen1_path = try std.fs.path.join(allocator, &.{ profile_dir, "gen-1" });
    defer allocator.free(gen1_path);
    std.Io.Dir.accessAbsolute(path_mod.currentIo(), gen1_path, .{}) catch |err| {
        try std.testing.expectEqual(error.FileNotFound, err);
        return;
    };
    return error.TestUnexpectedResult;
}

// Spec #12: Cannot delete active generation
test "deleteGeneration fails for active generation" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const allocator = test_env.ctx.allocator;

    const profile_dir = try std.fs.path.join(allocator, &.{ test_env.path, "profiles", "system" });
    defer allocator.free(profile_dir);
    var profile_dir_handle = try path_mod.makePathAndOpenDir(profile_dir);
    profile_dir_handle.close(path_mod.currentIo());

    const gc_roots_dir = try std.fs.path.join(allocator, &.{ test_env.path, "gc-roots" });
    defer allocator.free(gc_roots_dir);
    var gc_roots_dir_handle = try path_mod.makePathAndOpenDir(gc_roots_dir);
    gc_roots_dir_handle.close(path_mod.currentIo());

    // Create and activate generation 1
    const gen_path = try std.fs.path.join(allocator, &.{ profile_dir, "gen-1" });
    defer allocator.free(gen_path);
    var gen_dir = try path_mod.makePathAndOpenDir(gen_path);
    gen_dir.close(path_mod.currentIo());
    var manifest = generation.GenerationManifest.init(allocator, 1);
    defer manifest.deinit();
    try generation.writeManifest(&test_env.ctx, gen_path, &manifest);

    var profile_handle = try std.Io.Dir.openDirAbsolute(path_mod.currentIo(), profile_dir, .{});
    defer profile_handle.close(path_mod.currentIo());
    profile_handle.symLink(path_mod.currentIo(), "gen-1", "current", .{}) catch {};

    // Try to delete active generation - should fail
    const result = deleteGeneration(&test_env.ctx, gc_roots_dir, profile_dir, 1);
    try std.testing.expectError(GCRootsError.CannotDeleteActive, result);
}

test "failures to change keep markers and roots say which file and why" {
    if (std.os.linux.geteuid() == 0) return error.SkipZigTest;
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }
    const ctx = &test_env.ctx;
    const io = path_mod.currentIo();
    const profile_dir = try std.fs.path.join(ctx.allocator, &.{ test_env.path, "system" });
    defer ctx.allocator.free(profile_dir);
    const gc_roots_dir = try std.fs.path.join(ctx.allocator, &.{ test_env.path, "gc-roots" });
    defer ctx.allocator.free(gc_roots_dir);
    try test_env.tmp.dir.createDirPath(io, "system/gen-1");
    try test_env.tmp.dir.createDirPath(io, "gc-roots");

    try std.testing.expectError(GCRootsError.GenerationNotFound, keepGeneration(ctx, profile_dir, 7, null));
    try errors.expectExplained(ctx, GCRootsError.GenerationNotFound, .{ .subject = "system/gen-7" });

    var gen_dir = try test_env.tmp.dir.openDir(io, "system/gen-1", .{ .iterate = true });
    defer gen_dir.close(io);
    try gen_dir.setPermissions(io, .fromMode(0o555));
    defer gen_dir.setPermissions(io, .fromMode(0o755)) catch {};
    try std.testing.expectError(GCRootsError.PermissionDenied, keepGeneration(ctx, profile_dir, 1, null));
    try errors.expectExplained(ctx, GCRootsError.PermissionDenied, .{ .subject = "system/gen-1/" ++ KEEP_MARKER, .details = "AccessDenied" });

    var roots = try test_env.tmp.dir.openDir(io, "gc-roots", .{ .iterate = true });
    defer roots.close(io);
    try roots.setPermissions(io, .fromMode(0o555));
    defer roots.setPermissions(io, .fromMode(0o755)) catch {};
    try std.testing.expectError(GCRootsError.PermissionDenied, ensureCurrentRootForProfile(ctx, gc_roots_dir, profile_dir));
    try errors.expectExplained(ctx, GCRootsError.PermissionDenied, .{ .subject = "gc-roots/profiles/system", .details = "AccessDenied" });
}

test "unkeepGeneration removes the note too, or fails and leaves the marker" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }
    const ctx = &test_env.ctx;
    const allocator = ctx.allocator;
    const io = path_mod.currentIo();
    const profile_dir = try std.fs.path.join(allocator, &.{ test_env.path, "system" });
    defer allocator.free(profile_dir);
    try test_env.tmp.dir.createDirPath(io, "system/gen-1");

    var index: usize = 0;
    while (true) : (index += 1) {
        try keepGeneration(ctx, profile_dir, 1, "a note");
        var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = index });
        ctx.allocator = failing.allocator();
        const result = unkeepGenerationLocked(ctx, profile_dir, 1);
        ctx.allocator = allocator;
        if (result) |_| {
            try std.testing.expectError(error.FileNotFound, test_env.tmp.dir.access(io, "system/gen-1/" ++ KEEP_NOTE, .{}));
            break;
        } else |err| {
            try std.testing.expectEqual(GCRootsError.OutOfMemory, err);
            try std.testing.expect(try isExplicitlyKept(&test_env.ctx, profile_dir, 1));
        }
    }
}
