// Garbage Collection
//
// This module implements the filesystem-driven GC root and reachability model.
//
// GC is filesystem-driven and does not perform transitive dependency closure at GC time.
// A generation is already the realized closure of what's needed—all store paths referenced
// by the profile. GC keeps exactly what generations/pins reference.
//
// Algorithm:
// 1. Collect reachable set from gc-roots symlinks
// 2. Enumerate candidates in /mere/store/
// 3. Delete unreachable store objects
// 4. Delete unreferenced package archives from /mere/cache/packages
// 5. Prune unkept generations

const std = @import("std");
const repeat = @import("repeat.zig").repeat;
const generation = @import("generation.zig");
const profile_layout = @import("profile_layout.zig");
const gcroots = @import("gcroots.zig");
const scratch = @import("scratch.zig");
const mere = @import("mere.zig");
const errors = @import("errors.zig");
const package_mod = @import("package.zig");
const path_mod = @import("path.zig");
const repodb = @import("repodb.zig");
const repo_history = @import("repo_history.zig");
const store = @import("store.zig");
const activation_lock = @import("activation_lock.zig");
const fault_injection = @import("fault_injection.zig");
const ui = mere.ui;

/// GC error set
const Std = errors.StandardErrors;
pub const GCError = Std.OutOfMemory || Std.FileSystem || Std.PermissionDenied || error{
    NoRoots, // No GC roots found (dangerous to proceed)
    LockFailed,
};

fn mapGcFsError(err: anyerror) GCError {
    return switch (err) {
        error.OutOfMemory => GCError.OutOfMemory,
        error.AccessDenied, error.PermissionDenied, error.ReadOnlyFileSystem => GCError.PermissionDenied,
        else => GCError.FileSystem,
    };
}

/// The GCError for a failed file operation on `subject`, recording what was
/// being done and why it failed.
fn fsFailure(ctx: *mere.Context, err: anyerror, subject: []const u8, comptime doing: []const u8) GCError {
    return ctx.failFmt(mapGcFsError(err), subject, "failed to " ++ doing ++ " ({s})", .{@errorName(err)});
}

fn mapGCRootError(err: gcroots.GCRootsError) GCError {
    return switch (err) {
        gcroots.GCRootsError.OutOfMemory => GCError.OutOfMemory,
        gcroots.GCRootsError.PermissionDenied => GCError.PermissionDenied,
        else => GCError.FileSystem,
    };
}

pub const GCResult = struct {
    deleted_paths: std.ArrayList([]const u8),
    /// Abandoned store staging directories reclaimed under spec §4.3. Counted
    /// rather than listed: their names are random and mean nothing to a reader.
    reclaimed_staging: usize = 0,
    /// Named profiles converted to generations, or adopting an older
    /// release's change (§15.3.1); under dry_run, those that would be.
    converted_profiles: std.ArrayList([]const u8) = .empty,

    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator) GCResult {
        return GCResult{
            .deleted_paths = .empty,
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *GCResult) void {
        for (self.deleted_paths.items) |path| {
            self.allocator.free(path);
        }
        self.deleted_paths.deinit(self.allocator);
        for (self.converted_profiles.items) |path| self.allocator.free(path);
        self.converted_profiles.deinit(self.allocator);
    }

    fn addConverted(self: *GCResult, path: []const u8) GCError!void {
        const owned = self.allocator.dupe(u8, path) catch return GCError.OutOfMemory;
        self.converted_profiles.append(self.allocator, owned) catch {
            self.allocator.free(owned);
            return GCError.OutOfMemory;
        };
    }

    /// Add a path to the deleted list
    pub fn addDeleted(self: *GCResult, path: []const u8) GCError!void {
        const owned = self.allocator.dupe(u8, path) catch {
            return GCError.OutOfMemory;
        };
        self.deleted_paths.append(self.allocator, owned) catch {
            self.allocator.free(owned);
            return GCError.OutOfMemory;
        };
    }
};

/// Options for garbage collection
pub const GCOptions = struct {
    /// If true, don't actually delete anything, just report what would be deleted
    dry_run: bool = false,
};

/// Perform garbage collection.
///
/// The public entry point owns the process-wide store lock. The locked helper
/// keeps the activation mutex and filesystem work separate so callers already
/// inside a locked operation can use it without taking a second lock path.
pub fn collectGarbage(
    ctx: *mere.Context,
    options: GCOptions,
) GCError!GCResult {
    ctx.acquireStoreLockForMutation() catch |err| return switch (err) {
        error.OutOfMemory => GCError.OutOfMemory,
        error.PermissionDenied => GCError.PermissionDenied,
        else => GCError.FileSystem,
    };
    defer ctx.releaseStoreLock();
    return collectGarbageLocked(ctx, options);
}

fn collectGarbageLocked(
    ctx: *mere.Context,
    options: GCOptions,
) GCError!GCResult {
    activation_lock.mutex.lockUncancelable(path_mod.currentIo());
    defer activation_lock.mutex.unlock(path_mod.currentIo());

    const allocator = ctx.allocator;
    const gc_roots_dir = std.fs.path.join(allocator, &.{ ctx.root_path, "mere", "gc-roots" }) catch {
        return ctx.fail(GCError.OutOfMemory, ctx.root_path, "out of memory building gc-roots path");
    };
    defer allocator.free(gc_roots_dir);

    const store_dir = std.fs.path.join(allocator, &.{ ctx.root_path, "mere", "store" }) catch {
        return ctx.fail(GCError.OutOfMemory, ctx.root_path, "out of memory building store path");
    };
    defer allocator.free(store_dir);

    const profiles_dir = std.fs.path.join(allocator, &.{ ctx.root_path, "mere", "profiles" }) catch {
        return ctx.fail(GCError.OutOfMemory, ctx.root_path, "out of memory building profiles path");
    };
    defer allocator.free(profiles_dir);

    const package_pool_dir = std.fs.path.join(allocator, &.{ ctx.root_path, "mere", "cache", "packages" }) catch {
        return ctx.fail(GCError.OutOfMemory, ctx.root_path, "out of memory building package pool path");
    };
    defer allocator.free(package_pool_dir);

    const repo_root_dir = std.fs.path.join(allocator, &.{ ctx.root_path, "mere", "dev", "repo" }) catch {
        return ctx.fail(GCError.OutOfMemory, ctx.root_path, "out of memory building repo root path");
    };
    defer allocator.free(repo_root_dir);

    const system_profile_dir = std.fs.path.join(allocator, &.{ profiles_dir, "system" }) catch {
        return ctx.fail(GCError.OutOfMemory, profiles_dir, "out of memory building system profile path");
    };
    defer allocator.free(system_profile_dir);

    // Recreate the root selected by `current` before reachability collection.
    // This closes the restart window after activation committed its pointer but
    // before the previous process finished GC-root maintenance.
    if (std.Io.Dir.accessAbsolute(path_mod.currentIo(), system_profile_dir, .{})) |_| {
        gcroots.ensureCurrentRootForProfile(ctx, gc_roots_dir, system_profile_dir) catch |err| {
            return ctx.remapOrFail(err, mapGCRootError(err), gc_roots_dir, "failed to repair the active GC root before collection");
        };
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => return fsFailure(ctx, err, system_profile_dir, "inspect system profile for GC recovery"),
    }

    fault_injection.hit(.gc_before_collection) catch |err| switch (err) {
        error.InjectedFailure => return ctx.fail(GCError.FileSystem, gc_roots_dir, "fault injection checkpoint failed"),
    };
    var result = try collectGarbageAtPathsWithPackagePool(ctx, gc_roots_dir, store_dir, profiles_dir, package_pool_dir, repo_root_dir, options);
    errdefer result.deinit();
    fault_injection.hit(.gc_after_collection) catch |err| switch (err) {
        error.InjectedFailure => return ctx.fail(GCError.FileSystem, gc_roots_dir, "fault injection checkpoint failed"),
    };
    return result;
}

fn collectGarbageAtPaths(
    ctx: *mere.Context,
    gc_roots_dir: []const u8,
    store_dir: []const u8,
    profiles_dir: []const u8,
    options: GCOptions,
) GCError!GCResult {
    return collectGarbageAtPathsWithPackagePool(ctx, gc_roots_dir, store_dir, profiles_dir, null, null, options);
}

fn collectGarbageAtPathsWithPackagePool(
    ctx: *mere.Context,
    gc_roots_dir: []const u8,
    store_dir: []const u8,
    profiles_dir: []const u8,
    package_pool_dir: ?[]const u8,
    repo_root_dir: ?[]const u8,
    options: GCOptions,
) GCError!GCResult {
    const allocator = ctx.allocator;
    var result = GCResult.init(allocator);
    errdefer result.deinit();

    // Without knowing which generation is active, neither it nor its packages
    // are safe from what follows.
    const current_gen = try activeSystemGeneration(ctx, profiles_dir);

    // Step 1: Collect reachable store paths from gc-roots
    var reachable = try collectReachable(ctx, gc_roots_dir);
    defer {
        var iter = reachable.keyIterator();
        while (iter.next()) |key| {
            allocator.free(key.*);
        }
        reachable.deinit();
    }

    // Named profiles that cannot be read safely: they contribute no roots
    // and are neither converted nor pruned (§15.3.1).
    var skipped_profiles = std.StringHashMap(void).init(allocator);
    defer {
        var iter = skipped_profiles.keyIterator();
        while (iter.next()) |key| allocator.free(key.*);
        skipped_profiles.deinit();
    }
    try collectNamedProfileReachable(ctx, profiles_dir, &reachable, &skipped_profiles);

    // Safety check: refuse to run if no roots exist
    if (reachable.count() == 0) {
        return ctx.fail(GCError.NoRoots, gc_roots_dir, "no GC roots found");
    }

    // Step 2: Enumerate store candidates
    const io = path_mod.currentIo();
    var store_handle_opt: ?std.Io.Dir = null;
    store_handle_opt = std.Io.Dir.openDirAbsolute(io, store_dir, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return fsFailure(ctx, err, store_dir, "open store directory"),
    };
    if (store_handle_opt) |*store_handle| {
        defer store_handle.close(io);

        var iter = store_handle.iterate();
        while (true) {
            const entry = iter.next(io) catch |err| {
                return fsFailure(ctx, err, store_dir, "iterate store directory");
            };
            if (entry == null) break;
            const e = entry.?;

            // Only consider directories (don't follow symlinks)
            if (e.kind != .directory) continue;

            // .incoming holds staging directories, not store objects, so it is
            // never a deletion candidate here. It is swept separately below -
            // it used to be skipped outright, which meant a process killed
            // mid-install leaked its staging tree permanently.
            if (std.mem.eql(u8, e.name, ".incoming")) continue;

            // Build full store path
            const store_path = std.fs.path.join(allocator, &.{ store_dir, e.name }) catch {
                return ctx.fail(GCError.OutOfMemory, store_dir, "out of memory building store path");
            };
            defer allocator.free(store_path);

            // Check if reachable
            if (reachable.contains(store_path)) {
                continue; // Keep it
            }

            // Not reachable - candidate for deletion
            result.addDeleted(store_path) catch {
                return ctx.fail(GCError.OutOfMemory, store_path, "out of memory recording deleted path");
            };

            if (!options.dry_run) {
                // Clear immutable flags before deletion (hardened store objects have chattr +i)
                _ = store.clearImmutable(ctx, store_path);
                // Make directory writable before deletion (store paths are read-only)
                store.makeTreeWritable(ctx, store_path);
                // Actually delete
                std.Io.Dir.cwd().deleteTree(io, store_path) catch |err| {
                    switch (err) {
                        else => return fsFailure(ctx, err, store_path, "delete store path"),
                    }
                };
            }
        }
    }

    // Step 5 (spec §12): reclaim staging directories whose owner is gone.
    // Live staging keeps its claim, so this cannot disturb an install that is
    // in flight - including one belonging to another user.
    if (!options.dry_run) {
        const incoming_dir = std.fs.path.join(allocator, &.{ store_dir, ".incoming" }) catch {
            return ctx.fail(GCError.OutOfMemory, store_dir, "out of memory building incoming path");
        };
        defer allocator.free(incoming_dir);
        const swept = scratch.sweep(allocator, incoming_dir, scratch.DEFAULT_GRACE_SECONDS);
        result.reclaimed_staging = swept.reclaimed;
        if (swept.reclaimed > 0) {
            ctx.debug("reclaimed {d} abandoned staging director{s}", .{
                swept.reclaimed,
                if (swept.reclaimed == 1) @as([]const u8, "y") else "ies",
            });
        }
    }

    // Step 4: Prune unreferenced package archives
    if (package_pool_dir) |pool_dir| {
        const root_dir = repo_root_dir orelse return ctx.fail(GCError.FileSystem, pool_dir, "missing repo root for package pool GC");
        try prunePackagePool(ctx, pool_dir, root_dir, options, &result);
    }

    // Step 5: Prune unkept generations
    try pruneGenerations(ctx, profiles_dir, current_gen, gcroots.DEFAULT_RETENTION_COUNT, options, &result);
    try maintainNamedProfiles(ctx, profiles_dir, gcroots.DEFAULT_RETENTION_COUNT, options, &skipped_profiles, &result);

    return result;
}

fn prunePackagePool(
    ctx: *mere.Context,
    package_pool_dir: []const u8,
    repo_root_dir: []const u8,
    options: GCOptions,
    result: *GCResult,
) GCError!void {
    const allocator = ctx.allocator;
    var referenced = try collectReferencedPackageArchives(ctx, repo_root_dir);
    defer {
        var iter = referenced.keyIterator();
        while (iter.next()) |key| allocator.free(key.*);
        referenced.deinit();
    }

    const io = path_mod.currentIo();
    var pool_dir_opt: ?std.Io.Dir = null;
    pool_dir_opt = std.Io.Dir.openDirAbsolute(io, package_pool_dir, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return fsFailure(ctx, err, package_pool_dir, "open package pool"),
    };
    if (pool_dir_opt) |*pool_dir| {
        defer pool_dir.close(io);

        var iter = pool_dir.iterate();
        while (true) {
            const entry = iter.next(io) catch |err| {
                return fsFailure(ctx, err, package_pool_dir, "iterate package pool");
            };
            if (entry == null) break;
            const e = entry.?;

            if (e.kind != .file) continue;
            if (!std.mem.endsWith(u8, e.name, ".pkg.tar.zst")) continue;
            if (referenced.contains(e.name)) continue;

            const archive_path = std.fs.path.join(allocator, &.{ package_pool_dir, e.name }) catch {
                return ctx.fail(GCError.OutOfMemory, package_pool_dir, "out of memory building package archive path");
            };
            defer allocator.free(archive_path);

            result.addDeleted(archive_path) catch {
                return ctx.fail(GCError.OutOfMemory, archive_path, "out of memory recording deleted package archive");
            };

            if (!options.dry_run) {
                std.Io.Dir.deleteFileAbsolute(io, archive_path) catch |err| switch (err) {
                    error.FileNotFound => {},
                    else => return fsFailure(ctx, err, archive_path, "delete package archive"),
                };
            }
        }
    }
}

fn collectReferencedPackageArchives(
    ctx: *mere.Context,
    repo_root_dir: []const u8,
) GCError!std.StringHashMap(void) {
    const allocator = ctx.allocator;
    var referenced = std.StringHashMap(void).init(allocator);
    errdefer {
        var iter = referenced.keyIterator();
        while (iter.next()) |key| allocator.free(key.*);
        referenced.deinit();
    }

    const io = path_mod.currentIo();
    var repo_root_opt: ?std.Io.Dir = null;
    repo_root_opt = std.Io.Dir.openDirAbsolute(io, repo_root_dir, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return fsFailure(ctx, err, repo_root_dir, "open repo root"),
    };
    if (repo_root_opt) |*repo_root| {
        defer repo_root.close(io);

        var iter = repo_root.iterate();
        while (true) {
            const entry = iter.next(io) catch |err| {
                return fsFailure(ctx, err, repo_root_dir, "iterate repo root");
            };
            if (entry == null) break;
            const e = entry.?;

            if (e.kind != .directory) continue;

            const repo_dir = std.fs.path.join(allocator, &.{ repo_root_dir, e.name }) catch {
                return ctx.fail(GCError.OutOfMemory, repo_root_dir, "out of memory building repo path");
            };
            defer allocator.free(repo_dir);

            const current_db_path = std.fs.path.join(allocator, &.{ repo_dir, repo_history.REPO_DB_FILENAME }) catch {
                return ctx.fail(GCError.OutOfMemory, repo_dir, "out of memory building repo db path");
            };
            defer allocator.free(current_db_path);
            try collectReferencedPackageArchivesFromDb(ctx, current_db_path, &referenced);
        }
    }

    return referenced;
}

fn collectReferencedPackageArchivesFromDb(
    ctx: *mere.Context,
    db_path: []const u8,
    referenced: *std.StringHashMap(void),
) GCError!void {
    std.Io.Dir.accessAbsolute(path_mod.currentIo(), db_path, .{}) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return fsFailure(ctx, err, db_path, "access repository database"),
    };

    var db = repodb.RepoDB.init(ctx, db_path, true) catch |err| {
        return switch (err) {
            error.OutOfMemory => ctx.fail(GCError.OutOfMemory, db_path, "failed to open repository database"),
            error.PermissionDenied => ctx.remapOrFail(err, GCError.PermissionDenied, db_path, "permission denied opening repository database"),
            else => ctx.remapOrFail(err, GCError.FileSystem, db_path, "failed to open repository database"),
        };
    };
    defer {
        db.deinit();
        ctx.allocator.destroy(db);
    }

    const sqlite_db = db.db orelse return ctx.fail(GCError.FileSystem, db_path, "repository database is not open");
    const sql = "SELECT name, version, release, arch, archive_hash FROM packages;";
    var stmt: ?*repodb.c.sqlite3_stmt = null;
    const prepare_rc = repodb.c.sqlite3_prepare_v2(sqlite_db, sql.ptr, @intCast(sql.len), &stmt, null);
    if (prepare_rc != repodb.c.SQLITE_OK or stmt == null) {
        return ctx.failFmt(GCError.FileSystem, db_path, "failed to query package archive references: {s}", .{std.mem.span(repodb.c.sqlite3_errmsg(sqlite_db))});
    }
    defer _ = repodb.c.sqlite3_finalize(stmt.?);

    while (db.nextRow(stmt) catch |err| return switch (err) {
        error.OutOfMemory => GCError.OutOfMemory,
        error.CorruptData => ctx.remapOrFail(err, GCError.FileSystem, db_path, "failed to read package archive references"),
    }) {
        const name_c = repodb.c.sqlite3_column_text(stmt.?, 0);
        const version_c = repodb.c.sqlite3_column_text(stmt.?, 1);
        const release = repodb.c.sqlite3_column_int(stmt.?, 2);
        const arch_c = repodb.c.sqlite3_column_text(stmt.?, 3);
        const archive_hash_c = repodb.c.sqlite3_column_text(stmt.?, 4);

        if (name_c == null or version_c == null or arch_c == null or archive_hash_c == null) {
            return ctx.fail(GCError.FileSystem, db_path, "package row missing canonical archive fields");
        }

        const archive_hash = std.mem.span(archive_hash_c);
        if (!isValidArchiveHash(archive_hash)) {
            return ctx.fail(GCError.FileSystem, archive_hash, "package row has invalid archive_hash");
        }

        const archive_name = ctx.allocator.print(
            "{s}-{s}-{d}-{s}-{s}.pkg.tar.zst",
            .{
                std.mem.span(name_c),
                std.mem.span(version_c),
                @as(u32, @intCast(release)),
                std.mem.span(arch_c),
                archive_hash,
            },
        ) catch {
            return ctx.fail(GCError.OutOfMemory, db_path, "out of memory building archive name");
        };
        defer ctx.allocator.free(archive_name);

        try addReferencedArchiveName(ctx, referenced, archive_name);
    }
}

fn addReferencedArchiveName(
    ctx: *mere.Context,
    referenced: *std.StringHashMap(void),
    archive_name: []const u8,
) GCError!void {
    if (referenced.contains(archive_name)) return;

    const owned = ctx.allocator.dupe(u8, archive_name) catch {
        return ctx.fail(GCError.OutOfMemory, archive_name, "out of memory recording referenced package archive");
    };
    referenced.put(owned, {}) catch {
        ctx.allocator.free(owned);
        return ctx.fail(GCError.OutOfMemory, archive_name, "out of memory recording referenced package archive");
    };
}

fn isValidArchiveHash(archive_hash: []const u8) bool {
    if (archive_hash.len != 64) return false;
    for (archive_hash) |c| {
        const is_hex = (c >= '0' and c <= '9') or (c >= 'a' and c <= 'f');
        if (!is_hex) return false;
    }
    return true;
}

/// The active system generation, or null when there is none.
fn activeSystemGeneration(ctx: *mere.Context, profiles_dir: []const u8) GCError!?u32 {
    const profile_dir = std.fs.path.join(ctx.allocator, &.{ profiles_dir, "system" }) catch {
        return ctx.fail(GCError.OutOfMemory, profiles_dir, "out of memory building system profile path");
    };
    defer ctx.allocator.free(profile_dir);
    return generation.getCurrentGeneration(ctx, profile_dir) catch |err| return ctx.remapOrFail(err, switch (err) {
        error.OutOfMemory => GCError.OutOfMemory,
        error.PermissionDenied => GCError.PermissionDenied,
        else => GCError.FileSystem,
    }, profile_dir, "failed to read the current generation");
}

fn pruneGenerations(
    ctx: *mere.Context,
    profiles_dir: []const u8,
    current_gen: ?u32,
    retention_count: u32,
    options: GCOptions,
    result: *GCResult,
) GCError!void {
    const allocator = ctx.allocator;
    const system_profile_dir = std.fs.path.join(allocator, &.{ profiles_dir, "system" }) catch {
        return ctx.fail(GCError.OutOfMemory, profiles_dir, "out of memory building system profile path");
    };
    defer allocator.free(system_profile_dir);

    const store_root = std.fs.path.join(allocator, &.{ ctx.root_path, "mere", "store" }) catch {
        return ctx.fail(GCError.OutOfMemory, profiles_dir, "out of memory building store root path");
    };
    defer allocator.free(store_root);

    const all_gens = generation.listGenerations(ctx, store_root, system_profile_dir) catch |err| switch (err) {
        generation.GenerationError.ProfilesNotFound => return,
        generation.GenerationError.OutOfMemory => return ctx.fail(GCError.OutOfMemory, system_profile_dir, "out of memory listing generations"),
        generation.GenerationError.PermissionDenied => return ctx.remapOrFail(err, GCError.PermissionDenied, system_profile_dir, "permission denied listing generations"),
        else => return ctx.remapOrFail(err, GCError.FileSystem, system_profile_dir, "failed to list generations"),
    };
    defer allocator.free(all_gens);

    if (all_gens.len == 0) return;

    const kept_gens = gcroots.getKeptGenerations(ctx, store_root, system_profile_dir, retention_count) catch |err| switch (err) {
        gcroots.GCRootsError.OutOfMemory => return ctx.fail(GCError.OutOfMemory, system_profile_dir, "out of memory determining kept generations"),
        gcroots.GCRootsError.PermissionDenied => return ctx.remapOrFail(err, GCError.PermissionDenied, system_profile_dir, "permission denied reading keep markers"),
        else => return ctx.remapOrFail(err, GCError.FileSystem, system_profile_dir, "failed to determine kept generations"),
    };
    defer allocator.free(kept_gens);

    for (all_gens) |gen| {
        if (isKeptGeneration(gen, current_gen, kept_gens)) continue;

        const gen_path = generation.getGenerationPath(allocator, system_profile_dir, gen) catch {
            return ctx.fail(GCError.OutOfMemory, system_profile_dir, "out of memory building generation path");
        };
        defer allocator.free(gen_path);

        result.addDeleted(gen_path) catch {
            return ctx.fail(GCError.OutOfMemory, gen_path, "out of memory recording deleted path");
        };

        if (!options.dry_run) {
            std.Io.Dir.cwd().deleteTree(path_mod.currentIo(), gen_path) catch |err| {
                return switch (err) {
                    else => fsFailure(ctx, err, gen_path, "delete generation"),
                };
            };
        }
    }
}

fn collectNamedProfileReachable(
    ctx: *mere.Context,
    profiles_dir: []const u8,
    reachable: *std.StringHashMap(void),
    skipped: *std.StringHashMap(void),
) GCError!void {
    const allocator = ctx.allocator;
    const io = path_mod.currentIo();
    var profiles_handle = std.Io.Dir.openDirAbsolute(io, profiles_dir, .{ .iterate = true }) catch |err| {
        return switch (err) {
            error.FileNotFound => return, // No profiles directory = nothing to prune
            else => fsFailure(ctx, err, profiles_dir, "open profiles directory"),
        };
    };
    defer profiles_handle.close(io);

    var iter = profiles_handle.iterate();
    while (true) {
        const entry = iter.next(io) catch |err| {
            return fsFailure(ctx, err, profiles_dir, "iterate profiles directory");
        };
        if (entry == null) break;
        const e = entry.?;

        if (std.mem.eql(u8, e.name, "system")) continue;
        if (e.kind != .directory) {
            ui.emit.logFmtSeverity(ctx, .gc, .warn, "'{s}' in {s} is not a directory, so it is not a profile; skipped", .{ e.name, profiles_dir });
            continue;
        }

        const profile_dir = std.fs.path.join(allocator, &.{ profiles_dir, e.name }) catch {
            return ctx.fail(GCError.OutOfMemory, profiles_dir, "out of memory building profile path");
        };
        defer allocator.free(profile_dir);

        if (try collectNamedProfileRoots(ctx, profile_dir, reachable) != .rooted) {
            const name = allocator.dupe(u8, e.name) catch return ctx.fail(GCError.OutOfMemory, profile_dir, "out of memory recording a skipped profile");
            skipped.put(name, {}) catch {
                allocator.free(name);
                return ctx.fail(GCError.OutOfMemory, profile_dir, "out of memory recording a skipped profile");
            };
        }
    }
}

/// Why something about a profile is only warned about: the reason, after the
/// entry of the profile it is about when it is not about the whole profile.
const Why = struct {
    entry: ?[]const u8 = null,
    reason: []const u8,

    fn of(ctx: *const mere.Context, err: anyerror, profile_dir: []const u8) Why {
        const why: Why = .{ .reason = ctx.reasonFor(err) };
        const record = ctx.diagnostic_context orelse return why;
        if (!record.explains(err)) return why;
        const subject = record.subject orelse return why;
        if (subject.len <= profile_dir.len + 1 or !std.mem.startsWith(u8, subject, profile_dir) or subject[profile_dir.len] != '/') return why;
        return .{ .entry = subject[profile_dir.len + 1 ..], .reason = why.reason };
    }

    pub fn format(self: Why, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        if (self.entry) |entry| try writer.print("{s}: ", .{entry});
        try writer.writeAll(self.reason);
    }
};

/// Report a named profile that cannot be read safely, which GC then leaves
/// alone and takes no roots from (§15.3.1). Letting it fail collection
/// would let any user stop GC for everyone.
fn warnSkippedProfile(ctx: *mere.Context, profile_dir: []const u8, why: Why) void {
    ui.emit.logFmtSeverity(ctx, .gc, .warn, "profile {s} cannot be read safely ({f}): it is not converted or pruned, and the store objects only it uses may be removed", .{ profile_dir, why });
}

/// Report a named profile that clean could read for roots but not then
/// convert or prune; its store objects were kept.
fn warnUnmaintainedProfile(ctx: *mere.Context, profile_dir: []const u8, why: Why) void {
    ui.emit.logFmtSeverity(ctx, .gc, .warn, "profile {s} cannot be read safely ({f}), so it is not converted or pruned", .{ profile_dir, why });
}

const NamedRoots = enum {
    /// Its roots were added, and it may be converted and pruned.
    rooted,
    /// Every valid generation was added as a root, but a manifest could
    /// not be parsed: the profile is left as it is.
    held,
    /// It cannot be read safely: nothing was added, and it is left as it is.
    skipped,
};

/// Add a named profile's roots (§12): its kept set when it is converted,
/// otherwise every generation and a real `root/` directory, read relative
/// to the profile directory without following links.
fn collectNamedProfileRoots(
    ctx: *mere.Context,
    profile_dir: []const u8,
    reachable: *std.StringHashMap(void),
) GCError!NamedRoots {
    const allocator = ctx.allocator;
    const io = path_mod.currentIo();
    // Only what the profile's owner controls skips it. An I/O or resource
    // error fails the run as before, rather than letting store objects the
    // profile still uses be collected.
    var dir = profile_layout.openProfile(profile_dir) catch |err| switch (err) {
        error.FileNotFound => return .rooted,
        error.NotDir, error.SymLinkLoop => {
            warnSkippedProfile(ctx, profile_dir, .{ .reason = "it is a link" });
            return .skipped;
        },
        // Root is refused there only by something the user put in place,
        // such as a FUSE mount on the profile directory.
        error.AccessDenied, error.PermissionDenied => {
            if (std.os.linux.geteuid() != 0) return fsFailure(ctx, err, profile_dir, "open the profile");
            warnSkippedProfile(ctx, profile_dir, .{ .reason = "permission denied opening it" });
            return .skipped;
        },
        else => return fsFailure(ctx, err, profile_dir, "open profile directory"),
    };
    defer dir.close(io);
    // Root is refused inside another user's profile only by what that user
    // controls, such as a FUSE mount there, so that skips the profile too.
    const owner = try profile_layout.foreignOwner(ctx, dir, profile_dir);
    const user_controlled = owner != null;

    const store_root = std.fs.path.join(allocator, &.{ ctx.root_path, "mere", "store" }) catch {
        return ctx.fail(GCError.OutOfMemory, profile_dir, "out of memory building store root path");
    };
    defer allocator.free(store_root);

    const prior_record = ctx.diagnostic_context;
    var kept = profile_layout.retention(ctx, store_root, dir, profile_dir, gcroots.DEFAULT_RETENTION_COUNT) catch |err| {
        if (err == error.PermissionDenied and user_controlled) {
            warnSkippedProfile(ctx, profile_dir, .of(ctx, err, profile_dir));
            ctx.diagnostic_context = prior_record;
            return .skipped;
        }
        return err;
    };
    defer kept.deinit(allocator);

    var found: std.ArrayList([]const u8) = .empty;
    defer {
        for (found.items) |store_path| allocator.free(store_path);
        found.deinit(allocator);
    }
    var outcome: NamedRoots = .rooted;
    for (kept.rooted) |number| {
        if (try addManifestRoots(ctx, store_root, dir, profile_dir, number, user_controlled, &found, &outcome) == .skipped) return .skipped;
    }
    // A manifest that could not be parsed holds the profile unpruned, so
    // every other generation is a root too.
    if (outcome == .held and kept.prunable) {
        for (kept.all) |number| {
            if (kept.keeps(number)) continue;
            if (try addManifestRoots(ctx, store_root, dir, profile_dir, number, user_controlled, &found, &outcome) == .skipped) return .skipped;
        }
    }
    if (kept.root_dir) {
        if (try addManifestRoots(ctx, store_root, dir, profile_dir, null, user_controlled, &found, &outcome) == .skipped) return .skipped;
    }
    for (found.items) |store_path| try addReachable(ctx, reachable, store_path);
    return outcome;
}

/// Add the store paths `gen-<number>`'s manifest names to `found`, or a
/// real `root/`'s when number is null. A manifest that cannot be parsed is
/// reported and sets `outcome` to held; an unsafe one returns skipped.
fn addManifestRoots(
    ctx: *mere.Context,
    store_root: []const u8,
    dir: std.Io.Dir,
    profile_dir: []const u8,
    number: ?u32,
    user_controlled: bool,
    found: *std.ArrayList([]const u8),
    outcome: *NamedRoots,
) GCError!NamedRoots {
    const allocator = ctx.allocator;
    const prior_record = ctx.diagnostic_context;
    const read = if (number) |n|
        profile_layout.readGenerationManifest(ctx, store_root, dir, profile_dir, n)
    else
        profile_layout.readRootManifest(ctx, store_root, dir, profile_dir);
    var manifest = read catch |err| switch (err) {
        error.GenerationNotFound => {
            ctx.diagnostic_context = prior_record;
            return outcome.*;
        },
        error.InvalidManifest, error.ParseError, error.InvalidInput => {
            const what = "the store objects only it uses may be removed; the profile is not pruned";
            ui.emit.logFmtSeverity(ctx, .gc, .warn, "profile {s}: a manifest cannot be read ({f}), so " ++ what, .{ profile_dir, Why.of(ctx, err, profile_dir) });
            ctx.diagnostic_context = prior_record;
            outcome.* = .held;
            return outcome.*;
        },
        error.UnsafeManifest => {
            warnSkippedProfile(ctx, profile_dir, .of(ctx, err, profile_dir));
            ctx.diagnostic_context = prior_record;
            return .skipped;
        },
        error.PermissionDenied => {
            if (user_controlled) {
                warnSkippedProfile(ctx, profile_dir, .of(ctx, err, profile_dir));
                ctx.diagnostic_context = prior_record;
                return .skipped;
            }
            return GCError.PermissionDenied;
        },
        error.OutOfMemory => return GCError.OutOfMemory,
        else => return ctx.remap(err, GCError.FileSystem),
    };
    defer manifest.deinit();
    for (manifest.packages.items) |pkg| {
        const owned = allocator.dupe(u8, pkg.store_path) catch return ctx.fail(GCError.OutOfMemory, profile_dir, "out of memory recording a store path");
        found.append(allocator, owned) catch {
            allocator.free(owned);
            return ctx.fail(GCError.OutOfMemory, profile_dir, "out of memory recording a store path");
        };
    }
    return outcome.*;
}

/// Convert, adopt and prune every named profile not skipped (§12 step 4,
/// §15.3.1), relative to each profile directory and following no link, so
/// it is safe as root in a directory a user can write. A profile that is
/// broken or cannot be converted is reported and left as it is.
fn maintainNamedProfiles(
    ctx: *mere.Context,
    profiles_dir: []const u8,
    retention_count: u32,
    options: GCOptions,
    skipped: *const std.StringHashMap(void),
    result: *GCResult,
) GCError!void {
    const allocator = ctx.allocator;
    const io = path_mod.currentIo();
    var profiles_handle = std.Io.Dir.openDirAbsolute(io, profiles_dir, .{ .iterate = true }) catch |err| return switch (err) {
        error.FileNotFound => {},
        else => fsFailure(ctx, err, profiles_dir, "open profiles directory"),
    };
    defer profiles_handle.close(io);

    var iter = profiles_handle.iterate();
    while (iter.next(io) catch |err| {
        return fsFailure(ctx, err, profiles_dir, "iterate profiles directory");
    }) |entry| {
        if (entry.kind != .directory) continue;
        if (std.mem.eql(u8, entry.name, "system")) continue;
        if (skipped.contains(entry.name)) continue;
        const profile_dir = std.fs.path.join(allocator, &.{ profiles_dir, entry.name }) catch {
            return ctx.fail(GCError.OutOfMemory, profiles_dir, "out of memory building profile path");
        };
        defer allocator.free(profile_dir);
        try maintainNamedProfile(ctx, profile_dir, retention_count, options, result);
    }
}

fn maintainNamedProfile(
    ctx: *mere.Context,
    profile_dir: []const u8,
    retention_count: u32,
    options: GCOptions,
    result: *GCResult,
) GCError!void {
    const allocator = ctx.allocator;
    const io = path_mod.currentIo();
    var dir = profile_layout.openProfile(profile_dir) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return warnUnmaintainedProfile(ctx, profile_dir, .{ .reason = @errorName(err) }),
    };
    defer dir.close(io);

    const store_root = std.fs.path.join(allocator, &.{ ctx.root_path, "mere", "store" }) catch {
        return ctx.fail(GCError.OutOfMemory, profile_dir, "out of memory building store root path");
    };
    defer allocator.free(store_root);

    // What stops one profile is only warned about.
    const prior_record = ctx.diagnostic_context;
    {
        var before = profile_layout.retention(ctx, store_root, dir, profile_dir, retention_count) catch |err| switch (err) {
            error.OutOfMemory => return ctx.fail(GCError.OutOfMemory, profile_dir, "out of memory reading profile"),
            else => {
                defer ctx.diagnostic_context = prior_record;
                return warnUnmaintainedProfile(ctx, profile_dir, .of(ctx, err, profile_dir));
            },
        };
        defer before.deinit(allocator);
        if (before.broken) |why| {
            ui.emit.logFmtSeverity(ctx, .gc, .warn, "profile {s} is broken ({s}), so it is not pruned", .{ profile_dir, why.describe() });
            return;
        }
        if (before.needs_conversion and options.dry_run) {
            try result.addConverted(profile_dir);
            // What a conversion would leave cannot be pruned until it is made.
            return;
        }
        if (!options.dry_run and (before.needs_conversion or before.needs_link)) {
            _ = profile_layout.prepareIn(ctx, store_root, dir, profile_dir) catch |err| switch (err) {
                error.OutOfMemory => return ctx.fail(GCError.OutOfMemory, profile_dir, "out of memory converting profile"),
                else => {
                    ui.emit.logFmtSeverity(ctx, .gc, .warn, "cannot convert profile {s} ({s}), so it is not pruned", .{ profile_dir, ctx.reasonFor(err) });
                    ctx.diagnostic_context = prior_record;
                    return;
                },
            };
            if (before.needs_conversion) try result.addConverted(profile_dir);
        }
    }

    var kept = profile_layout.retention(ctx, store_root, dir, profile_dir, retention_count) catch |err| switch (err) {
        error.OutOfMemory => return ctx.fail(GCError.OutOfMemory, profile_dir, "out of memory reading profile"),
        else => {
            defer ctx.diagnostic_context = prior_record;
            return warnUnmaintainedProfile(ctx, profile_dir, .of(ctx, err, profile_dir));
        },
    };
    defer kept.deinit(allocator);
    if (kept.prunable) {
        for (kept.all) |number| {
            if (kept.keeps(number)) continue;
            const gen_path = generation.getGenerationPath(allocator, profile_dir, number) catch {
                return ctx.fail(GCError.OutOfMemory, profile_dir, "out of memory building generation path");
            };
            defer allocator.free(gen_path);
            if (!options.dry_run) {
                profile_layout.removeGeneration(ctx, dir, profile_dir, number) catch |err| {
                    ui.emit.logFmtSeverity(ctx, .gc, .warn, "cannot remove {s} ({s})", .{ gen_path, ctx.reasonFor(err) });
                    ctx.diagnostic_context = prior_record;
                    continue;
                };
            }
            try result.addDeleted(gen_path);
        }
    }
    if (!options.dry_run) {
        const removed = profile_layout.removeLeftovers(ctx, dir, profile_dir) catch |err| {
            ui.emit.logFmtSeverity(ctx, .gc, .warn, "cannot remove what interrupted work left in profile {s} ({s})", .{ profile_dir, ctx.reasonFor(err) });
            ctx.diagnostic_context = prior_record;
            return;
        };
        if (removed > 0) ctx.debug("removed {d} leftover entr{s} from {s}", .{ removed, if (removed == 1) @as([]const u8, "y") else "ies", profile_dir });
    }
}

fn isKeptGeneration(gen: u32, current: ?u32, kept: []const u32) bool {
    if (current) |cur| {
        if (gen == cur) return true;
    }
    for (kept) |k| {
        if (gen == k) return true;
    }
    return false;
}

/// Collect all reachable store paths from GC roots.
///
/// Returns a set of store paths that should be kept.
/// Walks the nested structure: gc-roots/profiles/<name>/{current, kept/gen-N}
fn collectReachable(
    ctx: *mere.Context,
    gc_roots_dir: []const u8,
) GCError!std.StringHashMap(void) {
    const allocator = ctx.allocator;
    var reachable = std.StringHashMap(void).init(allocator);
    errdefer {
        var iter = reachable.keyIterator();
        while (iter.next()) |key| {
            allocator.free(key.*);
        }
        reachable.deinit();
    }

    // Open gc-roots directory
    const io = path_mod.currentIo();
    var dir = std.Io.Dir.openDirAbsolute(io, gc_roots_dir, .{ .iterate = true }) catch |err| {
        return switch (err) {
            error.FileNotFound => reachable, // No roots dir = no roots
            else => fsFailure(ctx, err, gc_roots_dir, "open gc-roots"),
        };
    };
    defer dir.close(io);

    // Walk the gc-roots directory recursively to find all symlinks
    var walker = dir.walk(allocator) catch |err| {
        return fsFailure(ctx, err, gc_roots_dir, "walk gc-roots");
    };
    defer walker.deinit();

    while (walker.next(io) catch |err| {
        return fsFailure(ctx, err, gc_roots_dir, "iterate gc-roots");
    }) |entry| {
        // Only process symlinks (skip .note files, directories, etc)
        if (entry.kind != .sym_link) continue;

        // Build full path to the symlink
        const root_path = std.fs.path.join(allocator, &.{ gc_roots_dir, entry.path }) catch {
            return ctx.fail(GCError.OutOfMemory, gc_roots_dir, "out of memory building gc-root path");
        };
        defer allocator.free(root_path);

        // Read symlink target
        var target_buf: [std.fs.max_path_bytes]u8 = undefined;
        const target_len = std.Io.Dir.readLinkAbsolute(io, root_path, &target_buf) catch |err| {
            switch (err) {
                error.FileNotFound => continue,
                else => return fsFailure(ctx, err, root_path, "read gc-root"),
            }
        };
        const target = target_buf[0..target_len];

        var resolved_target: []const u8 = target;
        var resolved_owned: ?[]const u8 = null;
        if (!std.fs.path.isAbsolute(target)) {
            const base_dir = std.fs.path.dirname(root_path) orelse gc_roots_dir;
            resolved_owned = std.fs.path.resolvePosix(allocator, &.{ base_dir, target }) catch {
                return ctx.fail(GCError.OutOfMemory, root_path, "out of memory resolving gc-root target");
            };
            resolved_target = resolved_owned.?;
        }
        defer if (resolved_owned) |owned| allocator.free(owned);

        // Determine what store paths this root reaches
        try collectFromRoot(ctx, resolved_target, &reachable);
    }

    return reachable;
}

/// Collect store paths reachable from a single root.
///
/// If root points to a profile directory, read the manifest and extract store paths.
/// If root points directly to a store path, add that path.
fn collectFromRoot(
    ctx: *mere.Context,
    root_target: []const u8,
    reachable: *std.StringHashMap(void),
) GCError!void {
    const allocator = ctx.allocator;
    // Check if this is a profile directory (contains profile.kdl)
    const manifest_path = std.fs.path.join(allocator, &.{ root_target, generation.MANIFEST_FILENAME }) catch {
        return ctx.fail(GCError.OutOfMemory, root_target, "out of memory building manifest path");
    };
    defer allocator.free(manifest_path);

    // Try to read as a generation manifest
    if (std.Io.Dir.accessAbsolute(path_mod.currentIo(), manifest_path, .{})) |_| {
        // This is a generation - read manifest and extract store paths
        const store_root = std.fs.path.join(allocator, &.{ ctx.root_path, "mere", "store" }) catch {
            return ctx.fail(GCError.OutOfMemory, root_target, "out of memory building store root path");
        };
        defer allocator.free(store_root);

        var manifest = generation.readManifest(ctx, store_root, root_target) catch |err| {
            return switch (err) {
                error.OutOfMemory => ctx.fail(GCError.OutOfMemory, root_target, "out of memory reading generation manifest"),
                error.PermissionDenied => ctx.remapOrFail(err, GCError.PermissionDenied, root_target, "permission denied reading generation manifest"),
                error.FileSystem,
                error.InvalidManifest,
                error.GenerationNotFound,
                error.InvalidInput,
                error.ParseError,
                error.ProfilesNotFound,
                error.NoCurrentGeneration,
                error.NoPreviousGeneration,
                error.UnsafeManifest,
                => ctx.remapOrFail(err, GCError.FileSystem, root_target, "failed to read generation manifest"),
            };
        };
        defer manifest.deinit();

        for (manifest.packages.items) |pkg| {
            try addReachable(ctx, reachable, pkg.store_path);
        }
    } else |err| {
        switch (err) {
            error.FileNotFound => {},
            else => return fsFailure(ctx, err, manifest_path, "access manifest"),
        }
        // Not a generation - check if it's a direct store path
        // A store path looks like /mere/store/<hash>-<name>-<version>/
        if (std.mem.indexOf(u8, root_target, "/store/")) |_| {
            try addReachable(ctx, reachable, root_target);
        }
        // Also handle symlinks to symlinks (e.g., gc-roots/profiles/system/current -> profiles/system/current -> gen-N)
        // Try to resolve further
        var resolve_buf: [std.fs.max_path_bytes]u8 = undefined;
        if (readRootLink(root_target, &resolve_buf)) |resolved_len| {
            const next_target = resolve_buf[0..resolved_len];
            // Symlink targets are usually relative - activation writes
            // `current -> gen-N` - and must be resolved against the link's own
            // directory before use. Recursing with the raw target reached
            // accessAbsolute with a relative path, which asserts rather than
            // erroring: `mere store clean` panicked instead of reporting a
            // problem, and it does so as root.
            var next_owned: ?[]const u8 = null;
            defer if (next_owned) |owned| allocator.free(owned);
            const resolved_next: []const u8 = if (std.fs.path.isAbsolute(next_target))
                next_target
            else blk: {
                const base_dir = std.fs.path.dirname(root_target) orelse "/";
                next_owned = std.fs.path.resolvePosix(allocator, &.{ base_dir, next_target }) catch {
                    return ctx.fail(GCError.OutOfMemory, root_target, "out of memory resolving gc-root symlink target");
                };
                break :blk next_owned.?;
            };
            try collectFromRoot(ctx, resolved_next, reachable);
        } else |link_err| switch (link_err) {
            // No link, or nothing is there: it leads nowhere further.
            error.NotLink, error.FileNotFound, error.NotDir => {},
            // Taking any other failure for that would let GC collect what
            // the root keeps.
            else => return fsFailure(ctx, link_err, root_target, "read gc-root"),
        }
    }
}

fn readRootLink(root_target: []const u8, buffer: []u8) !usize {
    try fault_injection.hit(.gc_root_link_read);
    return std.Io.Dir.readLinkAbsolute(path_mod.currentIo(), root_target, buffer);
}

/// Add a store path to the reachable set.
fn addReachable(
    ctx: *mere.Context,
    reachable: *std.StringHashMap(void),
    store_path: []const u8,
) GCError!void {
    const allocator = ctx.allocator;
    // Normalize: remove trailing slash if present
    const normalized = if (store_path.len > 0 and store_path[store_path.len - 1] == '/')
        store_path[0 .. store_path.len - 1]
    else
        store_path;

    if (reachable.contains(normalized)) {
        return; // Already added
    }

    const owned = allocator.dupe(u8, normalized) catch {
        return ctx.fail(GCError.OutOfMemory, store_path, "out of memory adding reachable store path");
    };
    reachable.put(owned, {}) catch {
        allocator.free(owned);
        return ctx.fail(GCError.OutOfMemory, store_path, "out of memory adding reachable store path");
    };
}

// Tests

const TestRepoPackage = struct {
    name: []const u8,
    version: []const u8,
    release: u32,
    arch: []const u8,
    content_hash: []const u8,
    archive_hash: []const u8,
};

fn makeTestRepoPackage(ctx: *mere.Context, spec: TestRepoPackage) !package_mod.Package {
    var pkg = package_mod.Package.init(ctx);
    pkg.name = try ctx.allocator.dupe(u8, spec.name);
    pkg.version = try ctx.allocator.dupe(u8, spec.version);
    pkg.release = spec.release;
    pkg.arch = try ctx.allocator.dupe(u8, spec.arch);
    pkg.signature = try ctx.allocator.dupe(u8, "deadbeef");
    pkg.content_hash = try ctx.allocator.dupe(u8, spec.content_hash);
    pkg.archive_hash = try ctx.allocator.dupe(u8, spec.archive_hash);
    return pkg;
}

fn writeRepoStateDb(
    ctx: *mere.Context,
    state_dir: []const u8,
    pkgs: []const TestRepoPackage,
) !void {
    var state_dir_handle = try path_mod.makePathAndOpenDir(state_dir);
    state_dir_handle.close(path_mod.currentIo());

    const db_path = try std.fs.path.join(ctx.allocator, &.{ state_dir, repo_history.REPO_DB_FILENAME });
    defer ctx.allocator.free(db_path);

    var db = try repodb.RepoDB.init(ctx, db_path, false);
    defer {
        db.deinit();
        ctx.allocator.destroy(db);
    }

    for (pkgs) |spec| {
        var pkg = try makeTestRepoPackage(ctx, spec);
        defer pkg.deinit();
        _ = try db.insertPackageTransaction(&pkg, null);
    }
}

fn createPackagePoolArchive(
    allocator: std.mem.Allocator,
    package_pool_dir: []const u8,
    archive_name: []const u8,
) ![]const u8 {
    const archive_path = try std.fs.path.join(allocator, &.{ package_pool_dir, archive_name });
    errdefer allocator.free(archive_path);

    var file = try std.Io.Dir.createFileAbsolute(path_mod.currentIo(), archive_path, .{});
    defer file.close(path_mod.currentIo());
    try file.writeStreamingAll(path_mod.currentIo(), "archive");

    return archive_path;
}

// Spec #12: GC refuses to run with no roots (safety measure)
test "collectGarbage with no roots fails" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const allocator = test_env.ctx.allocator;

    const gc_roots_dir = try std.fs.path.join(allocator, &.{ test_env.path, "gc-roots" });
    defer allocator.free(gc_roots_dir);
    try path_mod.ensureDirExists(gc_roots_dir);

    const store_dir = try std.fs.path.join(allocator, &.{ test_env.path, "store" });
    defer allocator.free(store_dir);
    try path_mod.ensureDirExists(store_dir);

    const profiles_dir = try std.fs.path.join(allocator, &.{ test_env.path, "profiles" });
    defer allocator.free(profiles_dir);
    try path_mod.ensureDirExists(profiles_dir);

    // Create a store object
    const store_obj = try std.fs.path.join(allocator, &.{ store_dir, "abc123-test-1.0" });
    defer allocator.free(store_obj);
    try path_mod.ensureDirExists(store_obj);

    // GC should fail with NoRoots
    const result = collectGarbageAtPaths(&test_env.ctx, gc_roots_dir, store_dir, profiles_dir, .{});
    try std.testing.expectError(GCError.NoRoots, result);
}

test "public collectGarbage repairs a missing active current root" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const allocator = test_env.ctx.allocator;
    const store_dir = try std.fs.path.join(allocator, &.{ test_env.path, "mere", "store" });
    defer allocator.free(store_dir);
    const profile_dir = try std.fs.path.join(allocator, &.{ test_env.path, "mere", "profiles", "system" });
    defer allocator.free(profile_dir);
    const gen_dir = try std.fs.path.join(allocator, &.{ profile_dir, "gen-1" });
    defer allocator.free(gen_dir);
    try path_mod.ensureDirExists(store_dir);
    try path_mod.ensureDirExists(gen_dir);

    const hash = "abc1230000000000000000000000000000000000000000000000000000000000";
    const kept = try std.fs.path.join(allocator, &.{ store_dir, hash ++ "-kept-1.0" });
    defer allocator.free(kept);
    const orphan = try std.fs.path.join(allocator, &.{ store_dir, "def4560000000000000000000000000000000000000000000000000000000000-orphan-1.0" });
    defer allocator.free(orphan);
    try path_mod.ensureDirExists(kept);
    try path_mod.ensureDirExists(orphan);

    var manifest = generation.GenerationManifest.init(allocator, 1);
    defer manifest.deinit();
    try manifest.addPackage("kept", "1.0", 1, "x86_64", kept, hash);
    try generation.writeManifest(&test_env.ctx, gen_dir, &manifest);

    var profile_handle = try std.Io.Dir.openDirAbsolute(path_mod.currentIo(), profile_dir, .{});
    defer profile_handle.close(path_mod.currentIo());
    try profile_handle.symLink(path_mod.currentIo(), "gen-1", "current", .{});

    var result = try collectGarbage(&test_env.ctx, .{ .dry_run = true });
    defer result.deinit();
    try std.testing.expectEqual(@as(usize, 1), result.deleted_paths.items.len);
    try std.testing.expect(std.mem.endsWith(u8, result.deleted_paths.items[0], "orphan-1.0"));

    const gc_current = try std.fs.path.join(allocator, &.{ test_env.path, "mere", "gc-roots", "profiles", "system", "current" });
    defer allocator.free(gc_current);
    try std.Io.Dir.accessAbsolute(path_mod.currentIo(), gc_current, .{});
}

test "collectGarbage keeps rooted store paths" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const allocator = test_env.ctx.allocator;

    const gc_roots_dir = try std.fs.path.join(allocator, &.{ test_env.path, "gc-roots" });
    defer allocator.free(gc_roots_dir);
    try path_mod.ensureDirExists(gc_roots_dir);

    const store_dir = try std.fs.path.join(allocator, &.{ test_env.path, "store" });
    defer allocator.free(store_dir);
    try path_mod.ensureDirExists(store_dir);

    const profiles_dir = try std.fs.path.join(allocator, &.{ test_env.path, "profiles" });
    defer allocator.free(profiles_dir);
    try path_mod.ensureDirExists(profiles_dir);

    // Create two store objects
    const kept_obj = try std.fs.path.join(allocator, &.{ store_dir, "abc123-kept-1.0" });
    defer allocator.free(kept_obj);
    try path_mod.ensureDirExists(kept_obj);

    const unreachable_obj = try std.fs.path.join(allocator, &.{ store_dir, "def456-unreachable-2.0" });
    defer allocator.free(unreachable_obj);
    try path_mod.ensureDirExists(unreachable_obj);

    // Create a pin pointing to the kept object
    const pin_path = try std.fs.path.join(allocator, &.{ gc_roots_dir, "my-pin" });
    defer allocator.free(pin_path);

    var gc_roots_handle = try std.Io.Dir.openDirAbsolute(path_mod.currentIo(), gc_roots_dir, .{});
    defer gc_roots_handle.close(path_mod.currentIo());
    gc_roots_handle.symLink(path_mod.currentIo(), kept_obj, "my-pin", .{}) catch {};

    // GC should only want to delete unreachable
    var gc_result = try collectGarbageAtPaths(&test_env.ctx, gc_roots_dir, store_dir, profiles_dir, .{ .dry_run = true });
    defer gc_result.deinit();

    try std.testing.expectEqual(@as(usize, 1), gc_result.deleted_paths.items.len);
    try std.testing.expect(std.mem.endsWith(u8, gc_result.deleted_paths.items[0], "def456-unreachable-2.0"));
}

// Spec #12: GC preserves reachable store paths (generation manifest)
test "collectGarbage collects from generation manifest" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const allocator = test_env.ctx.allocator;

    const gc_roots_dir = try std.fs.path.join(allocator, &.{ test_env.path, "mere", "gc-roots" });
    defer allocator.free(gc_roots_dir);
    try path_mod.ensureDirExists(gc_roots_dir);

    const store_dir = try std.fs.path.join(allocator, &.{ test_env.path, "mere", "store" });
    defer allocator.free(store_dir);
    try path_mod.ensureDirExists(store_dir);

    const profiles_dir = try std.fs.path.join(allocator, &.{ test_env.path, "mere", "profiles" });
    defer allocator.free(profiles_dir);
    try path_mod.ensureDirExists(profiles_dir);

    const profile_dir = try std.fs.path.join(allocator, &.{ test_env.path, "mere", "profiles", "system" });
    defer allocator.free(profile_dir);
    try path_mod.ensureDirExists(profile_dir);

    // Create store objects
    const hash1 = "abc1230000000000000000000000000000000000000000000000000000000000";
    const hash2 = "def4560000000000000000000000000000000000000000000000000000000000";

    const pkg1_path = try std.fs.path.join(allocator, &.{ store_dir, hash1 ++ "-pkg1-1.0" });
    defer allocator.free(pkg1_path);
    try path_mod.ensureDirExists(pkg1_path);

    const pkg2_path = try std.fs.path.join(allocator, &.{ store_dir, hash2 ++ "-pkg2-2.0" });
    defer allocator.free(pkg2_path);
    try path_mod.ensureDirExists(pkg2_path);

    const unreachable_path = try std.fs.path.join(allocator, &.{ store_dir, "xyz789000000000000000000000000000000000000000000000000000000000a-old-0.1" });
    defer allocator.free(unreachable_path);
    try path_mod.ensureDirExists(unreachable_path);

    // Create a generation with pkg1 and pkg2
    const gen_dir = try std.fs.path.join(allocator, &.{ profile_dir, "gen-1" });
    defer allocator.free(gen_dir);
    try path_mod.ensureDirExists(gen_dir);

    var manifest = generation.GenerationManifest.init(allocator, 1);
    defer manifest.deinit();

    try manifest.addPackage(
        "pkg1",
        "1.0",
        1,
        "x86_64",
        pkg1_path,
        hash1,
    );
    try manifest.addPackage(
        "pkg2",
        "2.0",
        1,
        "x86_64",
        pkg2_path,
        hash2,
    );

    try generation.writeManifest(&test_env.ctx, gen_dir, &manifest);

    // Create gc-root pointing to generation
    var gc_roots_handle = try std.Io.Dir.openDirAbsolute(path_mod.currentIo(), gc_roots_dir, .{});
    defer gc_roots_handle.close(path_mod.currentIo());
    gc_roots_handle.symLink(path_mod.currentIo(), gen_dir, "gen-1", .{}) catch {};

    // GC should only want to delete unreachable (old-0.1)
    var gc_result = try collectGarbageAtPaths(&test_env.ctx, gc_roots_dir, store_dir, profiles_dir, .{ .dry_run = true });
    defer gc_result.deinit();

    try std.testing.expectEqual(@as(usize, 1), gc_result.deleted_paths.items.len);
    try std.testing.expect(std.mem.endsWith(u8, gc_result.deleted_paths.items[0], "-old-0.1"));
}

test "collectGarbage keeps every generation of a generational named profile" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const allocator = test_env.ctx.allocator;
    const io = path_mod.currentIo();

    const gc_roots_dir = try std.fs.path.join(allocator, &.{ test_env.path, "mere", "gc-roots" });
    defer allocator.free(gc_roots_dir);
    try path_mod.ensureDirExists(gc_roots_dir);
    const store_dir = try std.fs.path.join(allocator, &.{ test_env.path, "mere", "store" });
    defer allocator.free(store_dir);
    try path_mod.ensureDirExists(store_dir);
    const profiles_dir = try std.fs.path.join(allocator, &.{ test_env.path, "mere", "profiles" });
    defer allocator.free(profiles_dir);
    const profile_dir = try std.fs.path.join(allocator, &.{ profiles_dir, "dev" });
    defer allocator.free(profile_dir);
    try path_mod.ensureDirExists(profile_dir);

    const hashes = [_][]const u8{
        "aaa1110000000000000000000000000000000000000000000000000000000000",
        "bbb2220000000000000000000000000000000000000000000000000000000000",
    };
    const names = [_][]const u8{ "older", "newer" };
    for (hashes, names, 0..) |hash, name, i| {
        const store_path = try allocator.print("{s}/{s}-{s}-1.0", .{ store_dir, hash, name });
        defer allocator.free(store_path);
        try path_mod.ensureDirExists(store_path);

        const number: u32 = @intCast(i + 1);
        const gen_dir = try allocator.print("{s}/gen-{d}", .{ profile_dir, number });
        defer allocator.free(gen_dir);
        try path_mod.ensureDirExists(gen_dir);
        var manifest = generation.GenerationManifest.init(allocator, number);
        defer manifest.deinit();
        try manifest.addPackage(name, "1.0", 1, "x86_64", store_path, hash);
        try generation.writeManifest(&test_env.ctx, gen_dir, &manifest);
    }
    const unreachable_path = try std.fs.path.join(allocator, &.{ store_dir, "ccc3330000000000000000000000000000000000000000000000000000000000-old-0.1" });
    defer allocator.free(unreachable_path);
    try path_mod.ensureDirExists(unreachable_path);

    // current names gen-2, and root is the compatibility link to it.
    var profile_handle = try std.Io.Dir.openDirAbsolute(io, profile_dir, .{});
    defer profile_handle.close(io);
    try profile_handle.symLink(io, "gen-2", "current", .{});
    try profile_handle.symLink(io, "current", "root", .{});

    var gc_result = try collectGarbageAtPaths(&test_env.ctx, gc_roots_dir, store_dir, profiles_dir, .{ .dry_run = true });
    defer gc_result.deinit();

    try std.testing.expectEqual(@as(usize, 1), gc_result.deleted_paths.items.len);
    try std.testing.expect(std.mem.endsWith(u8, gc_result.deleted_paths.items[0], "-old-0.1"));
}

/// A store and named profiles for the tests of how clean treats them.
const NamedGcFixture = struct {
    env: *@import("test_helpers.zig").TestEnv,
    gc_roots_dir: []u8,
    store_dir: []u8,
    profiles_dir: []u8,

    const io_fn = path_mod.currentIo;

    fn init() !NamedGcFixture {
        const th = @import("test_helpers.zig");
        const env = try th.createTestEnv();
        const a = env.ctx.allocator;
        const gc_roots_dir = try std.fs.path.join(a, &.{ env.path, "mere", "gc-roots" });
        const store_dir = try std.fs.path.join(a, &.{ env.path, "mere", "store" });
        const profiles_dir = try std.fs.path.join(a, &.{ env.path, "mere", "profiles" });
        try path_mod.ensureDirExists(gc_roots_dir);
        try path_mod.ensureDirExists(store_dir);
        try path_mod.ensureDirExists(profiles_dir);
        return .{ .env = env, .gc_roots_dir = gc_roots_dir, .store_dir = store_dir, .profiles_dir = profiles_dir };
    }

    fn deinit(self: *NamedGcFixture) void {
        const a = self.env.ctx.allocator;
        a.free(self.gc_roots_dir);
        a.free(self.store_dir);
        a.free(self.profiles_dir);
        self.env.cleanup();
        std.testing.allocator.destroy(self.env);
    }

    /// The store object named `name`, created. Caller frees.
    fn object(self: *NamedGcFixture, name: []const u8) ![]u8 {
        const a = self.env.ctx.allocator;
        var hash: [64]u8 = undefined;
        @memset(&hash, '0');
        @memcpy(hash[0..@min(name.len, 8)], name[0..@min(name.len, 8)]);
        for (hash[0..@min(name.len, 8)]) |*c| {
            if (!std.ascii.isHex(c.*)) c.* = 'a';
        }
        const store_path = try a.print("{s}/{s}-{s}-1.0", .{ self.store_dir, hash, name });
        try path_mod.ensureDirExists(store_path);
        return store_path;
    }

    /// Write a realization of profile `profile` named `entry` holding the
    /// object `pkg`; generation null writes the single-root form.
    fn realization(self: *NamedGcFixture, profile_name: []const u8, entry: []const u8, number: ?u32, pkg: []const u8) !void {
        const a = self.env.ctx.allocator;
        const store_path = try self.object(pkg);
        defer a.free(store_path);
        const dir = try std.fs.path.join(a, &.{ self.profiles_dir, profile_name, entry });
        defer a.free(dir);
        try path_mod.ensureDirExists(dir);
        var manifest = if (number) |n| generation.GenerationManifest.init(a, n) else generation.GenerationManifest.initRoot(a);
        defer manifest.deinit();
        const base = std.fs.path.basename(store_path);
        try manifest.addPackage(pkg, "1.0", 1, "x86_64", store_path, base[0..64]);
        try generation.writeManifest(&self.env.ctx, dir, &manifest);
    }

    fn profile(self: *NamedGcFixture, name: []const u8) !std.Io.Dir {
        const a = self.env.ctx.allocator;
        const dir = try std.fs.path.join(a, &.{ self.profiles_dir, name });
        defer a.free(dir);
        try path_mod.ensureDirExists(dir);
        return std.Io.Dir.openDirAbsolute(io_fn(), dir, .{});
    }

    fn run(self: *NamedGcFixture, dry_run: bool) !GCResult {
        return collectGarbageAtPaths(&self.env.ctx, self.gc_roots_dir, self.store_dir, self.profiles_dir, .{ .dry_run = dry_run });
    }

    fn exists(self: *NamedGcFixture, sub: []const u8) bool {
        const a = self.env.ctx.allocator;
        const full = std.fs.path.join(a, &.{ self.profiles_dir, sub }) catch return false;
        defer a.free(full);
        _ = std.Io.Dir.cwd().statFile(io_fn(), full, .{ .follow_symlinks = false }) catch return false;
        return true;
    }
};

fn deletedEndsWith(result: GCResult, suffix: []const u8) bool {
    for (result.deleted_paths.items) |p| {
        if (std.mem.endsWith(u8, p, suffix)) return true;
    }
    return false;
}

test "collectGarbage deletes nothing when it cannot tell which is current" {
    var f = try NamedGcFixture.init();
    defer f.deinit();
    const io = path_mod.currentIo();
    for ([_][]const u8{ "gen-1", "gen-2", "gen-3", "gen-4" }, 1..) |name, number| {
        try f.realization("system", name, @intCast(number), name);
    }
    var dir = try f.profile("system");
    defer dir.close(io);
    // It leads to gen-1, but not by the name mere gives it.
    try dir.symLink(io, "../system/gen-1", "current", .{});

    // Another profile, so that there is something to keep.
    try f.realization("dev", "gen-1", 1, "one");
    var dev = try f.profile("dev");
    defer dev.close(io);
    try dev.symLink(io, "gen-1", "current", .{});
    try dev.symLink(io, "current", "root", .{});

    const package = try f.object("gen-1");
    defer f.env.ctx.allocator.free(package);

    try std.testing.expectError(GCError.FileSystem, f.run(false));
    try errors.expectExplained(&f.env.ctx, GCError.FileSystem, .{ .subject = "system/current", .details = "../system/gen-1" });
    try std.testing.expect(f.exists("system/gen-1"));
    // Its packages are still there too.
    try std.Io.Dir.accessAbsolute(io, package, .{});
}

test "collectGarbage says which file stopped it and why" {
    if (std.os.linux.geteuid() == 0) return error.SkipZigTest;
    var f = try NamedGcFixture.init();
    defer f.deinit();
    const io = path_mod.currentIo();
    const ctx = &f.env.ctx;
    try f.realization("dev", "gen-1", 1, "one");
    var dev = try f.profile("dev");
    defer dev.close(io);
    try dev.symLink(io, "gen-1", "current", .{});
    const unused = try f.object("unused");
    defer ctx.allocator.free(unused);

    {
        var store_handle = try std.Io.Dir.openDirAbsolute(io, f.store_dir, .{ .iterate = true });
        defer store_handle.close(io);
        try store_handle.setPermissions(io, .fromMode(0o555));
        defer store_handle.setPermissions(io, .fromMode(0o755)) catch {};
        try std.testing.expectError(GCError.PermissionDenied, f.run(false));
        try errors.expectExplained(ctx, GCError.PermissionDenied, .{ .subject = unused, .details = "AccessDenied" });
    }

    var manifest = try dev.openFile(io, "gen-1/" ++ generation.MANIFEST_FILENAME, .{});
    defer manifest.close(io);
    try manifest.setPermissions(io, .fromMode(0));
    try std.testing.expectError(GCError.PermissionDenied, f.run(false));
    try errors.expectExplained(ctx, GCError.PermissionDenied, .{ .subject = "dev/gen-1/" ++ generation.MANIFEST_FILENAME, .details = "failed to open the generation manifest" });
}

test "collectGarbage prunes a named profile's generations outside its kept set" {
    var f = try NamedGcFixture.init();
    defer f.deinit();
    const io = path_mod.currentIo();
    try f.realization("dev", "gen-1", 1, "one");
    try f.realization("dev", "gen-2", 2, "two");
    try f.realization("dev", "gen-3", 3, "three");
    try f.realization("dev", "gen-4", 4, "four");
    var dir = try f.profile("dev");
    defer dir.close(io);
    try dir.symLink(io, "gen-3", "current", .{});
    try dir.symLink(io, "current", "root", .{});
    try dir.writeFile(io, .{ .sub_path = "gen-1/.keep", .data = "" });
    // Leftovers of interrupted work.
    try dir.createDirPath(io, "gen-5.staging");
    try dir.createDirPath(io, ".root-new-0123");
    try dir.symLink(io, "gen-4", ".current.mere-tmp-0011223344556677", .{});

    var result = try f.run(false);
    defer result.deinit();

    // Kept: gen-3 (current), gen-3 and gen-4 (the last two), gen-1 (.keep).
    try std.testing.expect(deletedEndsWith(result, "/dev/gen-2"));
    try std.testing.expect(deletedEndsWith(result, "-two-1.0"));
    try std.testing.expect(!deletedEndsWith(result, "-one-1.0"));
    try std.testing.expect(!deletedEndsWith(result, "-three-1.0"));
    try std.testing.expect(!deletedEndsWith(result, "-four-1.0"));
    try std.testing.expect(!f.exists("dev/gen-2"));
    try std.testing.expect(f.exists("dev/gen-1"));
    try std.testing.expect(f.exists("dev/gen-4"));
    try std.testing.expect(!f.exists("dev/gen-5.staging"));
    try std.testing.expect(!f.exists("dev/.root-new-0123"));
    try std.testing.expect(!f.exists("dev/.current.mere-tmp-0011223344556677"));
    try std.testing.expectEqual(@as(usize, 0), result.converted_profiles.items.len);
}

test "collectGarbage converts a single-root named profile, and only reports it under dry run" {
    var f = try NamedGcFixture.init();
    defer f.deinit();
    const io = path_mod.currentIo();
    try f.realization("dev", "root", null, "tool");
    var dir = try f.profile("dev");
    defer dir.close(io);

    {
        var result = try f.run(true);
        defer result.deinit();
        try std.testing.expectEqual(@as(usize, 1), result.converted_profiles.items.len);
        try std.testing.expect(std.mem.endsWith(u8, result.converted_profiles.items[0], "/dev"));
        try std.testing.expect(!deletedEndsWith(result, "-tool-1.0"));
        try std.testing.expect(!f.exists("dev/current"));
    }

    var result = try f.run(false);
    defer result.deinit();
    try std.testing.expectEqual(@as(usize, 1), result.converted_profiles.items.len);
    try std.testing.expect(!deletedEndsWith(result, "-tool-1.0"));
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("gen-1", buf[0..try dir.readLink(io, "current", &buf)]);
    try std.testing.expectEqualStrings("current", buf[0..try dir.readLink(io, "root", &buf)]);

    // Converted, it needs nothing more.
    var again = try f.run(false);
    defer again.deinit();
    try std.testing.expectEqual(@as(usize, 0), again.converted_profiles.items.len);
}

test "collectGarbage skips a named profile it cannot read safely and goes on" {
    var f = try NamedGcFixture.init();
    defer f.deinit();
    const io = path_mod.currentIo();
    try f.realization("good", "gen-1", 1, "good");
    var good = try f.profile("good");
    defer good.close(io);
    try good.symLink(io, "gen-1", "current", .{});

    // A manifest that is a link to one elsewhere is not followed.
    try f.realization("elsewhere", "gen-1", 1, "linked");
    try f.realization("bad", "gen-1", 1, "bad");
    try f.realization("bad", "gen-2", 2, "bad2");
    try f.realization("bad", "gen-3", 3, "bad3");
    var bad = try f.profile("bad");
    defer bad.close(io);
    try bad.deleteFile(io, "gen-3/profile.kdl");
    const linked = try std.fs.path.join(f.env.ctx.allocator, &.{ f.profiles_dir, "elsewhere", "gen-1", "profile.kdl" });
    defer f.env.ctx.allocator.free(linked);
    try bad.symLink(io, linked, "gen-3/profile.kdl", .{});
    try bad.symLink(io, "gen-3", "current", .{});
    // Not a directory, so not a profile.
    var profiles = try std.Io.Dir.openDirAbsolute(io, f.profiles_dir, .{});
    defer profiles.close(io);
    try profiles.writeFile(io, .{ .sub_path = "stray", .data = "" });

    var result = try f.run(false);
    defer result.deinit();
    try std.testing.expect(!deletedEndsWith(result, "-good-1.0"));
    // The skipped profile roots nothing and is left as it is.
    try std.testing.expect(deletedEndsWith(result, "-bad-1.0"));
    try std.testing.expect(f.exists("bad/gen-1"));
    try std.testing.expect(f.exists("bad/gen-3/profile.kdl"));
    try std.testing.expect(!f.exists("bad/root"));
}

test "collectGarbage adopts an older release's root beside current and creates a missing link" {
    var f = try NamedGcFixture.init();
    defer f.deinit();
    const io = path_mod.currentIo();
    try f.realization("dev", "gen-1", 1, "one");
    try f.realization("dev", "root", null, "older");
    try f.realization("plain", "gen-1", 1, "plain");
    var dir = try f.profile("dev");
    defer dir.close(io);
    try dir.symLink(io, "gen-1", "current", .{});
    var plain = try f.profile("plain");
    defer plain.close(io);
    try plain.symLink(io, "gen-1", "current", .{});

    var result = try f.run(false);
    defer result.deinit();
    try std.testing.expectEqual(@as(usize, 1), result.converted_profiles.items.len);
    try std.testing.expect(std.mem.endsWith(u8, result.converted_profiles.items[0], "/dev"));
    try std.testing.expect(!deletedEndsWith(result, "-older-1.0"));
    try std.testing.expect(!deletedEndsWith(result, "-one-1.0"));
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("gen-2", buf[0..try dir.readLink(io, "current", &buf)]);
    try std.testing.expectEqualStrings("current", buf[0..try dir.readLink(io, "root", &buf)]);
    try std.testing.expect(!f.exists("dev/.adopting"));
    // A converted profile only lacking its link gets it, and is not
    // reported as converted.
    try std.testing.expectEqualStrings("current", buf[0..try plain.readLink(io, "root", &buf)]);
}

test "collectGarbage holds a named profile with an unparsable kept manifest unpruned" {
    var f = try NamedGcFixture.init();
    defer f.deinit();
    const io = path_mod.currentIo();
    try f.realization("dev", "gen-1", 1, "one");
    try f.realization("dev", "gen-2", 2, "two");
    try f.realization("dev", "gen-3", 3, "three");
    var dir = try f.profile("dev");
    defer dir.close(io);
    try dir.symLink(io, "gen-3", "current", .{});
    try dir.symLink(io, "current", "root", .{});
    try dir.writeFile(io, .{ .sub_path = "gen-3/profile.kdl", .data = "not a manifest {" });

    var result = try f.run(false);
    defer result.deinit();
    // gen-1 is outside the kept set but stays, and so do its objects.
    try std.testing.expect(f.exists("dev/gen-1"));
    try std.testing.expect(!deletedEndsWith(result, "-one-1.0"));
    try std.testing.expect(!deletedEndsWith(result, "-two-1.0"));
    // What only the unreadable manifest named is not protected.
    try std.testing.expect(deletedEndsWith(result, "-three-1.0"));
}

test "collectGarbage leaves a broken named profile unpruned and keeps what it uses" {
    var f = try NamedGcFixture.init();
    defer f.deinit();
    const io = path_mod.currentIo();
    try f.realization("dev", "gen-1", 1, "one");
    try f.realization("dev", "gen-2", 2, "two");
    try f.realization("dev", "gen-3", 3, "three");
    var dir = try f.profile("dev");
    defer dir.close(io);
    try dir.symLink(io, "elsewhere", "current", .{});

    var result = try f.run(false);
    defer result.deinit();
    try std.testing.expectEqual(@as(usize, 0), result.deleted_paths.items.len);
    try std.testing.expect(f.exists("dev/gen-1"));
    try std.testing.expectEqual(@as(usize, 0), result.converted_profiles.items.len);
}

// Spec #12: GC deletes unreachable store paths
test "collectGarbage actual deletion" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const allocator = test_env.ctx.allocator;

    const gc_roots_dir = try std.fs.path.join(allocator, &.{ test_env.path, "gc-roots" });
    defer allocator.free(gc_roots_dir);
    try path_mod.ensureDirExists(gc_roots_dir);

    const store_dir = try std.fs.path.join(allocator, &.{ test_env.path, "store" });
    defer allocator.free(store_dir);
    try path_mod.ensureDirExists(store_dir);

    const profiles_dir = try std.fs.path.join(allocator, &.{ test_env.path, "profiles" });
    defer allocator.free(profiles_dir);
    try path_mod.ensureDirExists(profiles_dir);

    // Create a store object to delete
    const to_delete = try std.fs.path.join(allocator, &.{ store_dir, "abc123-delete-me-1.0" });
    defer allocator.free(to_delete);
    try path_mod.ensureDirExists(to_delete);

    // Put a file inside it
    const inner_file = try std.fs.path.join(allocator, &.{ to_delete, "somefile" });
    defer allocator.free(inner_file);
    var file = try std.Io.Dir.createFileAbsolute(path_mod.currentIo(), inner_file, .{});
    file.close(path_mod.currentIo());

    // Create a kept object with a root
    const kept = try std.fs.path.join(allocator, &.{ store_dir, "def456-kept-2.0" });
    defer allocator.free(kept);
    try path_mod.ensureDirExists(kept);

    var gc_roots_handle = try std.Io.Dir.openDirAbsolute(path_mod.currentIo(), gc_roots_dir, .{});
    defer gc_roots_handle.close(path_mod.currentIo());
    gc_roots_handle.symLink(path_mod.currentIo(), kept, "my-pin", .{}) catch {};

    // Actually run GC (not dry-run)
    var gc_result = try collectGarbageAtPaths(&test_env.ctx, gc_roots_dir, store_dir, profiles_dir, .{ .dry_run = false });
    defer gc_result.deinit();

    try std.testing.expectEqual(@as(usize, 1), gc_result.deleted_paths.items.len);

    // Verify delete-me is gone
    std.Io.Dir.accessAbsolute(path_mod.currentIo(), to_delete, .{}) catch |err| {
        try std.testing.expectEqual(error.FileNotFound, err);
        return;
    };
    return error.TestUnexpectedResult;
}

// Spec #12: GC prunes unkept generations
test "collectGarbage prunes unkept generations" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const allocator = test_env.ctx.allocator;

    const gc_roots_dir = try std.fs.path.join(allocator, &.{ test_env.path, "gc-roots" });
    defer allocator.free(gc_roots_dir);
    try path_mod.ensureDirExists(gc_roots_dir);

    const store_dir = try std.fs.path.join(allocator, &.{ test_env.path, "store" });
    defer allocator.free(store_dir);
    try path_mod.ensureDirExists(store_dir);

    const profiles_dir = try std.fs.path.join(allocator, &.{ test_env.path, "profiles" });
    defer allocator.free(profiles_dir);
    try path_mod.ensureDirExists(profiles_dir);

    const profile_dir = try std.fs.path.join(allocator, &.{ profiles_dir, "system" });
    defer allocator.free(profile_dir);
    try path_mod.ensureDirExists(profile_dir);

    // Create a reachable store object and pin it so GC has roots.
    const kept_obj = try std.fs.path.join(allocator, &.{ store_dir, "abc123-kept-1.0" });
    defer allocator.free(kept_obj);
    try path_mod.ensureDirExists(kept_obj);

    var gc_roots_handle = try std.Io.Dir.openDirAbsolute(path_mod.currentIo(), gc_roots_dir, .{});
    defer gc_roots_handle.close(path_mod.currentIo());
    gc_roots_handle.symLink(path_mod.currentIo(), kept_obj, "my-pin", .{}) catch {};

    // Create generations 1-4 with valid manifests.
    for ([_]u32{ 1, 2, 3, 4 }) |gen| {
        const gen_dir = try generation.getGenerationPath(allocator, profile_dir, gen);
        defer allocator.free(gen_dir);
        try path_mod.ensureDirExists(gen_dir);

        var manifest = generation.GenerationManifest.init(allocator, gen);
        defer manifest.deinit();
        try manifest.addPackage(
            "pkg",
            "1.0",
            1,
            "x86_64",
            kept_obj,
            "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
        );
        try generation.writeManifest(&test_env.ctx, gen_dir, &manifest);
    }

    // Point current to gen-1 so it stays kept even though it's not recent.
    var profile_handle = try std.Io.Dir.openDirAbsolute(path_mod.currentIo(), profile_dir, .{});
    defer profile_handle.close(path_mod.currentIo());
    profile_handle.symLink(path_mod.currentIo(), "gen-1", "current", .{}) catch {};

    var gc_result = try collectGarbageAtPaths(&test_env.ctx, gc_roots_dir, store_dir, profiles_dir, .{ .dry_run = true });
    defer gc_result.deinit();

    try std.testing.expectEqual(@as(usize, 1), gc_result.deleted_paths.items.len);
    try std.testing.expect(std.mem.endsWith(u8, gc_result.deleted_paths.items[0], "gen-2"));
}

// Regression: `mere store generation keep` must create a GC root, otherwise
// `mere store clean` deletes store objects a kept generation still
// references even though the generation directory itself survives pruning.
test "collectGarbage preserves store paths from an explicitly kept generation outside the retention window" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const allocator = test_env.ctx.allocator;

    // collectFromRoot() rebuilds store_root as `<ctx.root_path>/mere/store`
    // when following a gc-root that points at a generation manifest, so
    // these paths must live under `mere/` to match ctx.root_path.
    const gc_roots_dir = try std.fs.path.join(allocator, &.{ test_env.path, "mere", "gc-roots" });
    defer allocator.free(gc_roots_dir);
    try path_mod.ensureDirExists(gc_roots_dir);

    const store_dir = try std.fs.path.join(allocator, &.{ test_env.path, "mere", "store" });
    defer allocator.free(store_dir);
    try path_mod.ensureDirExists(store_dir);

    const profiles_dir = try std.fs.path.join(allocator, &.{ test_env.path, "mere", "profiles" });
    defer allocator.free(profiles_dir);
    try path_mod.ensureDirExists(profiles_dir);

    const profile_dir = try std.fs.path.join(allocator, &.{ profiles_dir, "system" });
    defer allocator.free(profile_dir);
    try path_mod.ensureDirExists(profile_dir);

    // GenerationManifest.parse() doesn't persist a literal store_path - it
    // reconstructs `<store_root>/<content_hash>-<name>-<version>` from the
    // hash on read, so the on-disk directory name must match that pattern
    // exactly (see the sibling "collects from generation manifest" test).
    const old_hash = "aaaa000000000000000000000000000000000000000000000000000000000000";
    const old_obj = try std.fs.path.join(allocator, &.{ store_dir, old_hash ++ "-old-1.0" });
    defer allocator.free(old_obj);
    try path_mod.ensureDirExists(old_obj);

    const current_hash = "bbbb000000000000000000000000000000000000000000000000000000000000";
    const current_obj = try std.fs.path.join(allocator, &.{ store_dir, current_hash ++ "-current-1.0" });
    defer allocator.free(current_obj);
    try path_mod.ensureDirExists(current_obj);

    const gen1_dir = try generation.getGenerationPath(allocator, profile_dir, 1);
    defer allocator.free(gen1_dir);
    try path_mod.ensureDirExists(gen1_dir);
    {
        var manifest = generation.GenerationManifest.init(allocator, 1);
        defer manifest.deinit();
        try manifest.addPackage("old", "1.0", 1, "x86_64", old_obj, old_hash);
        try generation.writeManifest(&test_env.ctx, gen1_dir, &manifest);
    }

    // retention_count=2 (the default) means gen-1 falls outside the
    // automatic retention window once gen-2 and gen-3 exist.
    for ([_]u32{ 2, 3 }) |gen| {
        const gen_dir = try generation.getGenerationPath(allocator, profile_dir, gen);
        defer allocator.free(gen_dir);
        try path_mod.ensureDirExists(gen_dir);
        var manifest = generation.GenerationManifest.init(allocator, gen);
        defer manifest.deinit();
        try manifest.addPackage("current", "1.0", 1, "x86_64", current_obj, current_hash);
        try generation.writeManifest(&test_env.ctx, gen_dir, &manifest);
    }

    var profile_handle = try std.Io.Dir.openDirAbsolute(path_mod.currentIo(), profile_dir, .{});
    defer profile_handle.close(path_mod.currentIo());
    profile_handle.symLink(path_mod.currentIo(), "gen-3", "current", .{}) catch {};

    // What `mere store generation keep 1` now does end-to-end: mark the
    // .keep file, then sync GC roots so the mark actually protects anything.
    try gcroots.keepGeneration(&test_env.ctx, profile_dir, 1, null);
    try gcroots.updateRoots(&test_env.ctx, store_dir, gc_roots_dir, profile_dir, gcroots.DEFAULT_RETENTION_COUNT);

    var gc_result = try collectGarbageAtPaths(&test_env.ctx, gc_roots_dir, store_dir, profiles_dir, .{ .dry_run = true });
    defer gc_result.deinit();

    for (gc_result.deleted_paths.items) |deleted| {
        try std.testing.expect(!std.mem.endsWith(u8, deleted, "-old-1.0"));
    }
}

test "gc mapGcFsError preserves actionable classes" {
    try std.testing.expectEqual(GCError.OutOfMemory, mapGcFsError(error.OutOfMemory));
    try std.testing.expectEqual(GCError.PermissionDenied, mapGcFsError(error.AccessDenied));
    // EPERM, as from an immutable store object, and a read-only file system.
    try std.testing.expectEqual(GCError.PermissionDenied, mapGcFsError(error.PermissionDenied));
    try std.testing.expectEqual(GCError.PermissionDenied, mapGcFsError(error.ReadOnlyFileSystem));
    try std.testing.expectEqual(GCError.FileSystem, mapGcFsError(error.FileNotFound));
}

test "collectGarbage deletes nothing when it cannot follow a root" {
    var f = try NamedGcFixture.init();
    defer f.deinit();
    defer fault_injection.clearForTest();
    const io = path_mod.currentIo();
    const a = f.env.ctx.allocator;
    const kept = try f.object("kept");
    defer a.free(kept);
    // A root that reaches the object through another link.
    const link = try std.fs.path.join(a, &.{ f.env.path, "mere", "link" });
    defer a.free(link);
    try std.Io.Dir.symLinkAbsolute(io, kept, link, .{});
    var roots = try std.Io.Dir.openDirAbsolute(io, f.gc_roots_dir, .{});
    defer roots.close(io);
    try roots.symLink(io, link, "pin", .{});
    // Something else to keep, so that no roots is not what stops it.
    try f.realization("dev", "gen-1", 1, "one");

    fault_injection.setForTest(.gc_root_link_read, .fail);
    try std.testing.expectError(GCError.FileSystem, f.run(false));
    try errors.expectExplained(&f.env.ctx, GCError.FileSystem, .{ .subject = link, .details = "InjectedFailure" });
    try std.Io.Dir.accessAbsolute(io, kept, .{});

    // A stale root is no reason to stop: one whose target is gone, or whose
    // path now leads through a file.
    try roots.symLink(io, "/nonexistent/gen-1", "gone", .{});
    const stale = try std.fs.path.join(a, &.{ f.env.path, "mere", "file", "gen-1" });
    defer a.free(stale);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = std.fs.path.dirname(stale).?, .data = "" });
    try roots.symLink(io, stale, "stale", .{});
    var result = try f.run(false);
    defer result.deinit();
    try std.testing.expect(!deletedEndsWith(result, "-kept-1.0"));
}

test "addReachable normalizes trailing slash" {
    const allocator = std.testing.allocator;

    var reachable = std.StringHashMap(void).init(allocator);
    defer {
        var iter = reachable.keyIterator();
        while (iter.next()) |key| {
            allocator.free(key.*);
        }
        reachable.deinit();
    }

    var ctx = mere.Context.init(allocator, null);
    defer ctx.deinit();

    try addReachable(&ctx, &reachable, "/mere/store/abc-pkg-1.0/");
    try addReachable(&ctx, &reachable, "/mere/store/abc-pkg-1.0"); // No trailing slash

    // Should only have one entry (deduplicated)
    try std.testing.expectEqual(@as(u32, 1), reachable.count());
    try std.testing.expect(reachable.contains("/mere/store/abc-pkg-1.0"));
}

// Spec #12: GC preserves reachable store paths referenced by generation manifests and pins
test "collectGarbage preserves store paths from both pins and generation manifests" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const allocator = test_env.ctx.allocator;

    const gc_roots_dir = try std.fs.path.join(allocator, &.{ test_env.path, "mere", "gc-roots" });
    defer allocator.free(gc_roots_dir);
    try path_mod.ensureDirExists(gc_roots_dir);

    const store_dir = try std.fs.path.join(allocator, &.{ test_env.path, "mere", "store" });
    defer allocator.free(store_dir);
    try path_mod.ensureDirExists(store_dir);

    const profiles_dir = try std.fs.path.join(allocator, &.{ test_env.path, "mere", "profiles" });
    defer allocator.free(profiles_dir);
    try path_mod.ensureDirExists(profiles_dir);

    const profile_dir = try std.fs.path.join(allocator, &.{ profiles_dir, "system" });
    defer allocator.free(profile_dir);
    try path_mod.ensureDirExists(profile_dir);

    // Create three store objects: two reachable (one via pin, one via generation), one unreachable
    const pinned_obj = try std.fs.path.join(allocator, &.{ store_dir, "aaa1110000000000000000000000000000000000000000000000000000000000-pinned-1.0" });
    defer allocator.free(pinned_obj);
    try path_mod.ensureDirExists(pinned_obj);

    const gen_hash = "bbb2220000000000000000000000000000000000000000000000000000000000";
    const gen_obj = try std.fs.path.join(allocator, &.{ store_dir, gen_hash ++ "-gen-pkg-2.0" });
    defer allocator.free(gen_obj);
    try path_mod.ensureDirExists(gen_obj);

    const unreachable_obj = try std.fs.path.join(allocator, &.{ store_dir, "ccc3330000000000000000000000000000000000000000000000000000000000-orphan-3.0" });
    defer allocator.free(unreachable_obj);
    try path_mod.ensureDirExists(unreachable_obj);

    // Create a pin root pointing to pinned_obj
    var gc_roots_handle = try std.Io.Dir.openDirAbsolute(path_mod.currentIo(), gc_roots_dir, .{});
    defer gc_roots_handle.close(path_mod.currentIo());
    gc_roots_handle.symLink(path_mod.currentIo(), pinned_obj, "my-pin", .{}) catch {};

    // Create a generation with gen_obj referenced in its manifest
    const gen_dir = try std.fs.path.join(allocator, &.{ profile_dir, "gen-1" });
    defer allocator.free(gen_dir);
    try path_mod.ensureDirExists(gen_dir);

    var manifest = generation.GenerationManifest.init(allocator, 1);
    defer manifest.deinit();
    try manifest.addPackage(
        "gen-pkg",
        "2.0",
        1,
        "x86_64",
        gen_obj,
        gen_hash,
    );
    try generation.writeManifest(&test_env.ctx, gen_dir, &manifest);

    // Create gc-root symlink pointing to the generation directory
    gc_roots_handle.symLink(path_mod.currentIo(), gen_dir, "gen-root", .{}) catch {};

    // Run GC in dry-run mode
    var gc_result = try collectGarbageAtPaths(&test_env.ctx, gc_roots_dir, store_dir, profiles_dir, .{ .dry_run = true });
    defer gc_result.deinit();

    // Only the unreachable object should be marked for deletion
    try std.testing.expectEqual(@as(usize, 1), gc_result.deleted_paths.items.len);
    try std.testing.expect(std.mem.endsWith(u8, gc_result.deleted_paths.items[0], "-orphan-3.0"));

    // Verify both reachable objects still exist
    std.Io.Dir.accessAbsolute(path_mod.currentIo(), pinned_obj, .{}) catch return error.TestUnexpectedResult;
    std.Io.Dir.accessAbsolute(path_mod.currentIo(), gen_obj, .{}) catch return error.TestUnexpectedResult;
}

// Spec #12: GC deletes unreachable store paths
test "collectGarbage deletes multiple unreachable store paths" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const allocator = test_env.ctx.allocator;

    const gc_roots_dir = try std.fs.path.join(allocator, &.{ test_env.path, "gc-roots" });
    defer allocator.free(gc_roots_dir);
    try path_mod.ensureDirExists(gc_roots_dir);

    const store_dir = try std.fs.path.join(allocator, &.{ test_env.path, "store" });
    defer allocator.free(store_dir);
    try path_mod.ensureDirExists(store_dir);

    const profiles_dir = try std.fs.path.join(allocator, &.{ test_env.path, "profiles" });
    defer allocator.free(profiles_dir);
    try path_mod.ensureDirExists(profiles_dir);

    // Create one rooted store object
    const kept_obj = try std.fs.path.join(allocator, &.{ store_dir, "aaa111-kept-1.0" });
    defer allocator.free(kept_obj);
    try path_mod.ensureDirExists(kept_obj);

    var gc_roots_handle = try std.Io.Dir.openDirAbsolute(path_mod.currentIo(), gc_roots_dir, .{});
    defer gc_roots_handle.close(path_mod.currentIo());
    gc_roots_handle.symLink(path_mod.currentIo(), kept_obj, "keep-pin", .{}) catch {};

    // Create two unreachable store objects with files inside
    const orphan1 = try std.fs.path.join(allocator, &.{ store_dir, "bbb222-orphan1-1.0" });
    defer allocator.free(orphan1);
    try path_mod.ensureDirExists(orphan1);
    {
        const f_path = try std.fs.path.join(allocator, &.{ orphan1, "file.txt" });
        defer allocator.free(f_path);
        var f = try std.Io.Dir.createFileAbsolute(path_mod.currentIo(), f_path, .{});
        f.close(path_mod.currentIo());
    }

    const orphan2 = try std.fs.path.join(allocator, &.{ store_dir, "ccc333-orphan2-2.0" });
    defer allocator.free(orphan2);
    try path_mod.ensureDirExists(orphan2);
    {
        const f_path = try std.fs.path.join(allocator, &.{ orphan2, "data.bin" });
        defer allocator.free(f_path);
        var f = try std.Io.Dir.createFileAbsolute(path_mod.currentIo(), f_path, .{});
        f.close(path_mod.currentIo());
    }

    // Actually run GC (not dry-run)
    var gc_result = try collectGarbageAtPaths(&test_env.ctx, gc_roots_dir, store_dir, profiles_dir, .{ .dry_run = false });
    defer gc_result.deinit();

    // Both orphans should be deleted
    try std.testing.expectEqual(@as(usize, 2), gc_result.deleted_paths.items.len);

    // Verify orphans are gone
    std.Io.Dir.accessAbsolute(path_mod.currentIo(), orphan1, .{}) catch |err| {
        try std.testing.expectEqual(error.FileNotFound, err);
        std.Io.Dir.accessAbsolute(path_mod.currentIo(), orphan2, .{}) catch |err2| {
            try std.testing.expectEqual(error.FileNotFound, err2);
            // Verify kept object still exists
            std.Io.Dir.accessAbsolute(path_mod.currentIo(), kept_obj, .{}) catch return error.TestUnexpectedResult;
            return;
        };
        return error.TestUnexpectedResult;
    };
    return error.TestUnexpectedResult;
}

// Spec #12: GC only deletes store directories, not symlinks or files
test "collectGarbage only deletes directories in store" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const allocator = test_env.ctx.allocator;

    const gc_roots_dir = try std.fs.path.join(allocator, &.{ test_env.path, "gc-roots" });
    defer allocator.free(gc_roots_dir);
    try path_mod.ensureDirExists(gc_roots_dir);

    const store_dir = try std.fs.path.join(allocator, &.{ test_env.path, "store" });
    defer allocator.free(store_dir);
    try path_mod.ensureDirExists(store_dir);

    const profiles_dir = try std.fs.path.join(allocator, &.{ test_env.path, "profiles" });
    defer allocator.free(profiles_dir);
    try path_mod.ensureDirExists(profiles_dir);

    // Create a rooted store object so GC has roots and will run
    const kept_obj = try std.fs.path.join(allocator, &.{ store_dir, "aaa111-kept-1.0" });
    defer allocator.free(kept_obj);
    try path_mod.ensureDirExists(kept_obj);

    var gc_roots_handle = try std.Io.Dir.openDirAbsolute(path_mod.currentIo(), gc_roots_dir, .{});
    defer gc_roots_handle.close(path_mod.currentIo());
    gc_roots_handle.symLink(path_mod.currentIo(), kept_obj, "keep-pin", .{}) catch {};

    // Create an unreachable directory (should be deleted)
    const unreachable_dir = try std.fs.path.join(allocator, &.{ store_dir, "bbb222-orphan-1.0" });
    defer allocator.free(unreachable_dir);
    try path_mod.ensureDirExists(unreachable_dir);

    // Create a plain file in the store (should NOT be deleted by GC)
    const store_file = try std.fs.path.join(allocator, &.{ store_dir, "stray-file.txt" });
    defer allocator.free(store_file);
    {
        var f = try std.Io.Dir.createFileAbsolute(path_mod.currentIo(), store_file, .{});
        try f.writeStreamingAll(path_mod.currentIo(), "stray file");
        f.close(path_mod.currentIo());
    }

    // Create a symlink in the store (should NOT be deleted by GC)
    var store_handle = try std.Io.Dir.openDirAbsolute(path_mod.currentIo(), store_dir, .{});
    defer store_handle.close(path_mod.currentIo());
    store_handle.symLink(path_mod.currentIo(), "/some/target", "stray-symlink", .{}) catch {};

    const store_symlink = try std.fs.path.join(allocator, &.{ store_dir, "stray-symlink" });
    defer allocator.free(store_symlink);

    // Run GC for real
    var gc_result = try collectGarbageAtPaths(&test_env.ctx, gc_roots_dir, store_dir, profiles_dir, .{ .dry_run = false });
    defer gc_result.deinit();

    // Only the unreachable directory should be deleted
    try std.testing.expectEqual(@as(usize, 1), gc_result.deleted_paths.items.len);
    try std.testing.expect(std.mem.endsWith(u8, gc_result.deleted_paths.items[0], "bbb222-orphan-1.0"));

    // Verify the directory is gone
    std.Io.Dir.accessAbsolute(path_mod.currentIo(), unreachable_dir, .{}) catch |err| {
        try std.testing.expectEqual(error.FileNotFound, err);

        // Verify the plain file still exists
        std.Io.Dir.accessAbsolute(path_mod.currentIo(), store_file, .{}) catch return error.TestUnexpectedResult;

        // Verify the symlink still exists (check via readLink)
        var link_buf: [std.fs.max_path_bytes]u8 = undefined;
        _ = std.Io.Dir.readLinkAbsolute(path_mod.currentIo(), store_symlink, &link_buf) catch return error.TestUnexpectedResult;

        return;
    };
    return error.TestUnexpectedResult;
}

// Spec #12: .keep marker causes generation to be preserved during GC pruning
test "collectGarbage preserves explicitly kept generations" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const allocator = test_env.ctx.allocator;

    const gc_roots_dir = try std.fs.path.join(allocator, &.{ test_env.path, "gc-roots" });
    defer allocator.free(gc_roots_dir);
    try path_mod.ensureDirExists(gc_roots_dir);

    const store_dir = try std.fs.path.join(allocator, &.{ test_env.path, "store" });
    defer allocator.free(store_dir);
    try path_mod.ensureDirExists(store_dir);

    const profiles_dir = try std.fs.path.join(allocator, &.{ test_env.path, "profiles" });
    defer allocator.free(profiles_dir);
    try path_mod.ensureDirExists(profiles_dir);

    const profile_dir = try std.fs.path.join(allocator, &.{ profiles_dir, "system" });
    defer allocator.free(profile_dir);
    try path_mod.ensureDirExists(profile_dir);

    // Create a store object referenced by all generations
    const pkg_obj = try std.fs.path.join(allocator, &.{ store_dir, "aaa111-pkg-1.0" });
    defer allocator.free(pkg_obj);
    try path_mod.ensureDirExists(pkg_obj);

    // Create a pin so GC has roots and will run
    var gc_roots_handle = try std.Io.Dir.openDirAbsolute(path_mod.currentIo(), gc_roots_dir, .{});
    defer gc_roots_handle.close(path_mod.currentIo());
    gc_roots_handle.symLink(path_mod.currentIo(), pkg_obj, "keep-pin", .{}) catch {};

    // Create generations 1-5 with valid manifests
    for ([_]u32{ 1, 2, 3, 4, 5 }) |gen| {
        const gen_dir = try generation.getGenerationPath(allocator, profile_dir, gen);
        defer allocator.free(gen_dir);
        try path_mod.ensureDirExists(gen_dir);

        var manifest = generation.GenerationManifest.init(allocator, gen);
        defer manifest.deinit();
        try manifest.addPackage(
            "pkg",
            "1.0",
            1,
            "x86_64",
            pkg_obj,
            "aaa1110000000000000000000000000000000000000000000000000000000000",
        );
        try generation.writeManifest(&test_env.ctx, gen_dir, &manifest);
    }

    // Point current to gen-5
    var profile_handle = try std.Io.Dir.openDirAbsolute(path_mod.currentIo(), profile_dir, .{});
    defer profile_handle.close(path_mod.currentIo());
    profile_handle.symLink(path_mod.currentIo(), "gen-5", "current", .{}) catch {};

    // Explicitly keep gen-1 with a .keep marker
    try gcroots.keepGeneration(&test_env.ctx, profile_dir, 1, "important baseline");

    // Run GC in dry-run mode (DEFAULT_RETENTION_COUNT = 2, so keeps gen-4, gen-5 by recency)
    // gen-1 should also be kept due to .keep marker
    // gen-2 and gen-3 should be pruned
    var gc_result = try collectGarbageAtPaths(&test_env.ctx, gc_roots_dir, store_dir, profiles_dir, .{ .dry_run = true });
    defer gc_result.deinit();

    // Should prune exactly gen-2 and gen-3
    try std.testing.expectEqual(@as(usize, 2), gc_result.deleted_paths.items.len);

    // Verify the pruned generations are gen-2 and gen-3 (not gen-1)
    var found_gen2 = false;
    var found_gen3 = false;
    for (gc_result.deleted_paths.items) |deleted_path| {
        if (std.mem.endsWith(u8, deleted_path, "gen-2")) found_gen2 = true;
        if (std.mem.endsWith(u8, deleted_path, "gen-3")) found_gen3 = true;
        // gen-1 must NOT be in the deleted list
        try std.testing.expect(!std.mem.endsWith(u8, deleted_path, "gen-1"));
    }
    try std.testing.expect(found_gen2);
    try std.testing.expect(found_gen3);
}

test "collectGarbage prunes unreferenced package pool archives" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const allocator = test_env.ctx.allocator;

    const gc_roots_dir = try std.fs.path.join(allocator, &.{ test_env.path, "gc-roots" });
    defer allocator.free(gc_roots_dir);
    try path_mod.ensureDirExists(gc_roots_dir);

    const store_dir = try std.fs.path.join(allocator, &.{ test_env.path, "store" });
    defer allocator.free(store_dir);
    try path_mod.ensureDirExists(store_dir);

    const profiles_dir = try std.fs.path.join(allocator, &.{ test_env.path, "profiles" });
    defer allocator.free(profiles_dir);
    try path_mod.ensureDirExists(profiles_dir);

    const package_pool_dir = try std.fs.path.join(allocator, &.{ test_env.path, "mere", "cache", "packages" });
    defer allocator.free(package_pool_dir);
    try path_mod.ensureDirExists(package_pool_dir);

    const repo_root_dir = try std.fs.path.join(allocator, &.{ test_env.path, "mere", "dev", "repo" });
    defer allocator.free(repo_root_dir);
    try path_mod.ensureDirExists(repo_root_dir);

    const kept_obj = try std.fs.path.join(allocator, &.{ store_dir, "aaa111-kept-1.0" });
    defer allocator.free(kept_obj);
    try path_mod.ensureDirExists(kept_obj);

    var gc_roots_handle = try std.Io.Dir.openDirAbsolute(path_mod.currentIo(), gc_roots_dir, .{});
    defer gc_roots_handle.close(path_mod.currentIo());
    gc_roots_handle.symLink(path_mod.currentIo(), kept_obj, "keep-pin", .{}) catch {};

    const repo_dir = try std.fs.path.join(allocator, &.{ repo_root_dir, "local" });
    defer allocator.free(repo_dir);
    try path_mod.ensureDirExists(repo_dir);

    try writeRepoStateDb(&test_env.ctx, repo_dir, &.{
        .{
            .name = "bash",
            .version = "5.3",
            .release = 2,
            .arch = "x86_64",
            .content_hash = repeat("1", 64),
            .archive_hash = repeat("a", 64),
        },
    });

    const kept_current_name = "bash-5.3-2-x86_64-" ++ repeat("a", 64) ++ ".pkg.tar.zst";
    const orphan_name = "grep-3.12-1-x86_64-" ++ repeat("c", 64) ++ ".pkg.tar.zst";

    const kept_current_path = try createPackagePoolArchive(allocator, package_pool_dir, kept_current_name);
    defer allocator.free(kept_current_path);
    const orphan_path = try createPackagePoolArchive(allocator, package_pool_dir, orphan_name);
    defer allocator.free(orphan_path);

    var gc_result = try collectGarbageAtPathsWithPackagePool(
        &test_env.ctx,
        gc_roots_dir,
        store_dir,
        profiles_dir,
        package_pool_dir,
        repo_root_dir,
        .{ .dry_run = false },
    );
    defer gc_result.deinit();

    try std.testing.expectEqual(@as(usize, 1), gc_result.deleted_paths.items.len);
    try std.testing.expect(std.mem.endsWith(u8, gc_result.deleted_paths.items[0], orphan_name));

    std.Io.Dir.accessAbsolute(path_mod.currentIo(), orphan_path, .{}) catch |err| {
        try std.testing.expectEqual(error.FileNotFound, err);
    };
    std.Io.Dir.accessAbsolute(path_mod.currentIo(), kept_current_path, .{}) catch return error.TestUnexpectedResult;
}

// Regression: a gc-root can chain through a symlink whose target is relative -
// activation writes `current -> gen-N` that way - and collectFromRoot recursed
// with the raw target. The next hop then reached accessAbsolute with a relative
// path, which asserts instead of returning an error, so `mere store clean`
// aborted rather than reporting anything. Triggered whenever the chained
// generation has no readable manifest, e.g. a partially written one.
test "collectReachable follows a gc-root through a relative symlink without aborting" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }
    const alloc = std.testing.allocator;

    const profiles = try std.fs.path.join(alloc, &.{ test_env.path, "profiles", "system" });
    defer alloc.free(profiles);
    const gen_dir = try std.fs.path.join(alloc, &.{ profiles, "gen-1" });
    defer alloc.free(gen_dir);
    try path_mod.ensureDirExists(gen_dir);

    // `current -> gen-1`, relative, exactly as activation writes it, and with
    // no manifest inside gen-1 so the chain is actually walked.
    {
        var d = try path_mod.openExistingDir(profiles);
        defer d.close(path_mod.currentIo());
        try d.symLink(path_mod.currentIo(), "gen-1", "current", .{});
    }

    const gc_roots = try std.fs.path.join(alloc, &.{ test_env.path, "gc-roots", "profiles", "system" });
    defer alloc.free(gc_roots);
    try path_mod.ensureDirExists(gc_roots);
    const current_abs = try std.fs.path.join(alloc, &.{ profiles, "current" });
    defer alloc.free(current_abs);
    {
        var d = try path_mod.openExistingDir(gc_roots);
        defer d.close(path_mod.currentIo());
        try d.symLink(path_mod.currentIo(), current_abs, "current", .{});
    }

    const gc_roots_base = try std.fs.path.join(alloc, &.{ test_env.path, "gc-roots" });
    defer alloc.free(gc_roots_base);

    var reachable = try collectReachable(&test_env.ctx, gc_roots_base);
    defer {
        var it = reachable.keyIterator();
        while (it.next()) |k| test_env.ctx.allocator.free(k.*);
        reachable.deinit();
    }
    // Nothing to reach - the point is that it returns instead of aborting.
    try std.testing.expectEqual(@as(usize, 0), reachable.count());
}
