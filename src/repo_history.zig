const std = @import("std");
const repeat = @import("repeat.zig").repeat;
const mere = @import("mere.zig");
const errors = @import("errors.zig");
const RepoDB = @import("repodb.zig").RepoDB;
const sign = @import("sign.zig");
const path_mod = @import("path.zig");

const Std = errors.StandardErrors;
pub const Error = Std.OutOfMemory || Std.FileSystem || Std.PermissionDenied || Std.InvalidInput || error{
    StateNotFound,
};

/// Default number of versions to keep per (name, arch) during auto-prune.
/// Keeps the newly imported version plus 2 previous versions.
pub const DEFAULT_KEEP_VERSIONS: u32 = 3;

pub const STAGING_STATE_DIR = ".next";

/// Fixed database filename used by all repositories.
pub const REPO_DB_FILENAME = "repo.db";

/// Fixed signature filename for the repository database.
pub const REPO_SIG_FILENAME = "repo.db.sig";

fn mapFs(err: anyerror) Error {
    return switch (err) {
        error.OutOfMemory => Error.OutOfMemory,
        error.AccessDenied => Error.PermissionDenied,
        else => Error.FileSystem,
    };
}

fn deleteTreeIfExists(path: []const u8) Error!void {
    path_mod.deleteTreeAbsolute(path) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return mapFs(err),
    };
}

fn stagingStatePath(allocator: std.mem.Allocator, repo_dir: []const u8) Error![]const u8 {
    return std.fs.path.join(allocator, &.{ repo_dir, STAGING_STATE_DIR }) catch Error.OutOfMemory;
}

fn currentDbPath(allocator: std.mem.Allocator, repo_dir: []const u8) []const u8 {
    return std.fs.path.join(allocator, &.{ repo_dir, REPO_DB_FILENAME }) catch return &.{};
}

/// Publish `new_db`/`new_sig` (already fully written, e.g. staged files) into
/// `live_db_path`/`live_sig_path` as a coherent pair. A crash between the two
/// destination renames would otherwise leave a mismatched db/sig on disk;
/// this backs up whatever is currently live first and rolls back to it on
/// any partial failure.
fn replaceLiveDbAndSigWithRollback(
    ctx: *mere.Context,
    new_db: []const u8,
    new_sig: []const u8,
    live_db_path: []const u8,
    live_sig_path: []const u8,
) Error!void {
    const io = path_mod.currentIo();
    const allocator = ctx.allocator;

    const db_backup = allocator.print("{s}.bak", .{live_db_path}) catch return Error.OutOfMemory;
    defer allocator.free(db_backup);
    const sig_backup = allocator.print("{s}.bak", .{live_sig_path}) catch return Error.OutOfMemory;
    defer allocator.free(sig_backup);

    // A backup left by an earlier publish is replaced by the rename below
    // if it is still there.
    ctx.ignore(std.Io.Dir.deleteFileAbsolute(io, db_backup), "removing an old database backup");
    ctx.ignore(std.Io.Dir.deleteFileAbsolute(io, sig_backup), "removing an old signature backup");

    var moved_live_db = false;
    var moved_live_sig = false;
    var restore: Restore = .{};

    std.Io.Dir.renameAbsolute(live_db_path, db_backup, io) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return ctx.fail(mapFs(err), live_db_path, "could not move the live database aside"),
    };
    moved_live_db = path_mod.fileExists(db_backup);

    std.Io.Dir.renameAbsolute(live_sig_path, sig_backup, io) catch |err| switch (err) {
        error.FileNotFound => {},
        else => {
            if (moved_live_db) restore.moveBack(io, db_backup, live_db_path);
            return restore.fail(ctx, err, live_sig_path, "could not move the live signature aside");
        },
    };
    moved_live_sig = path_mod.fileExists(sig_backup);

    std.Io.Dir.renameAbsolute(new_db, live_db_path, io) catch |err| {
        if (moved_live_sig) restore.moveBack(io, sig_backup, live_sig_path);
        if (moved_live_db) restore.moveBack(io, db_backup, live_db_path);
        return restore.fail(ctx, err, live_db_path, "could not publish the new database");
    };

    std.Io.Dir.renameAbsolute(new_sig, live_sig_path, io) catch |err| {
        // With a backup, the rename below replaces the new database; without
        // one, removing it is what keeps an unsigned database from being live.
        if (moved_live_db) {
            restore.moveBack(io, db_backup, live_db_path);
        } else {
            restore.remove(io, live_db_path);
        }
        if (moved_live_sig) restore.moveBack(io, sig_backup, live_sig_path);
        return restore.fail(ctx, err, live_sig_path, "could not publish the new signature");
    };

    // The pair is live; a backup left behind is replaced by the next publish.
    ctx.ignore(std.Io.Dir.deleteFileAbsolute(io, db_backup), "removing the database backup after publishing");
    ctx.ignore(std.Io.Dir.deleteFileAbsolute(io, sig_backup), "removing the signature backup after publishing");
}

/// The steps that undo a failed publish. A step that fails leaves the live
/// database and signature missing or mismatched, so each one is reported
/// with the error that started the rollback, saying what to do by hand,
/// instead of being dropped.
const Restore = struct {
    /// A rollback has at most two steps: the database and the signature.
    failed: [2]Failure = undefined,
    count: usize = 0,

    const Failure = struct { err: anyerror, step: Step };

    const Step = union(enum) {
        move_back: struct { backup: []const u8, live: []const u8 },
        remove: []const u8,
    };

    fn moveBack(self: *Restore, io: std.Io, backup: []const u8, live: []const u8) void {
        self.record(std.Io.Dir.renameAbsolute(backup, live, io), .{ .move_back = .{ .backup = backup, .live = live } });
    }

    fn remove(self: *Restore, io: std.Io, live: []const u8) void {
        self.record(std.Io.Dir.deleteFileAbsolute(io, live), .{ .remove = live });
    }

    fn record(self: *Restore, result: anytype, step: Step) void {
        if (result) |_| {} else |err| {
            self.failed[self.count] = .{ .err = err, .step = step };
            self.count += 1;
        }
    }

    fn fail(self: Restore, ctx: *mere.Context, err: anyerror, subject: []const u8, comptime what: []const u8) Error {
        if (self.count == 0) return ctx.failFmt(mapFs(err), subject, what ++ ": {s}", .{@errorName(err)});

        // The next publish removes the backups first, so this must be done
        // before then.
        const after = "; the repository's database and signature are missing or do not match until this is done by hand, before publishing again";
        var todo: std.ArrayList(u8) = .empty;
        defer todo.deinit(ctx.allocator);
        self.describe(ctx.allocator, &todo) catch {
            // Without the list, still say that the undo failed and where
            // the backups are.
            return ctx.failFmt(mapFs(err), subject, what ++ ": {s}; undoing it also failed: move the .bak files beside it back" ++ after, .{@errorName(err)});
        };
        return ctx.failFmt(mapFs(err), subject, what ++ ": {s}; undoing it also failed: {s}" ++ after, .{ @errorName(err), todo.items });
    }

    fn describe(self: Restore, allocator: std.mem.Allocator, todo: *std.ArrayList(u8)) error{OutOfMemory}!void {
        for (self.failed[0..self.count], 0..) |failure, i| {
            if (i > 0) try todo.appendSlice(allocator, ", and ");
            const text = switch (failure.step) {
                .move_back => |paths| try allocator.print("move {s} back to {s} ({s})", .{ paths.backup, paths.live, @errorName(failure.err) }),
                .remove => |live| try allocator.print("remove the unsigned {s} ({s})", .{ live, @errorName(failure.err) }),
            };
            defer allocator.free(text);
            try todo.appendSlice(allocator, text);
        }
    }
};

pub const Staged = struct {
    ctx: *mere.Context,
    repo_dir: []const u8,
    state_path: []const u8,
    db: *RepoDB,
    db_path: []const u8,
    sig_path: []const u8,
    lock_fd: std.posix.fd_t,
    committed: bool,

    pub fn commit(self: *Staged) !void {
        // Every failure but running out of memory leaves a record bound to
        // the error returned, so a caller keeping it (Context.remapOrFail)
        // does not pick up a stale one.
        const key_path = sign.resolveSigningKey(self.ctx, null) catch |err| {
            return switch (err) {
                error.OutOfMemory => Error.OutOfMemory,
                error.PermissionDenied => self.ctx.remapOrFail(err, Error.PermissionDenied, self.repo_dir, "cannot read the signing key"),
                else => self.ctx.remapOrFail(err, Error.FileSystem, self.repo_dir, "cannot find the signing key"),
            };
        };
        defer self.ctx.allocator.free(key_path);

        _ = sign.writeSignatureFileWithResolver(self.ctx, self.db_path, self.sig_path, null, null) catch |err| {
            return switch (err) {
                error.OutOfMemory => Error.OutOfMemory,
                error.PermissionDenied => self.ctx.remapOrFail(err, Error.PermissionDenied, self.sig_path, "cannot write the signature"),
                else => self.ctx.remapOrFail(err, Error.FileSystem, self.sig_path, "cannot sign the staged database"),
            };
        };

        // Flat layout: publish staged db and sig to repo root as a coherent
        // pair, with rollback on partial failure.
        const root_db = std.fs.path.join(self.ctx.allocator, &.{ self.repo_dir, REPO_DB_FILENAME }) catch {
            return Error.OutOfMemory;
        };
        defer self.ctx.allocator.free(root_db);
        const root_sig = std.fs.path.join(self.ctx.allocator, &.{ self.repo_dir, REPO_SIG_FILENAME }) catch {
            return Error.OutOfMemory;
        };
        defer self.ctx.allocator.free(root_sig);

        try replaceLiveDbAndSigWithRollback(self.ctx, self.db_path, self.sig_path, root_db, root_sig);

        self.committed = true;
    }

    /// Clean up. If not committed, removes the staging directory.
    /// Always releases the lock.
    pub fn deinit(self: *Staged) void {
        self.db.deinit();
        self.ctx.allocator.destroy(self.db);

        if (!self.committed) {
            self.ctx.ignore(path_mod.deleteTreeAbsolute(self.state_path), "removing an uncommitted repository stage");
        }

        _ = std.c.flock(self.lock_fd, std.c.LOCK.UN);
        _ = std.c.close(self.lock_fd);

        self.ctx.allocator.free(self.state_path);
        self.ctx.allocator.free(self.db_path);
        self.ctx.allocator.free(self.sig_path);
    }
};

/// Create a staged next-state directory with a copy of the current DB.
///
/// 1. Acquire exclusive lock on `<repo_dir>/repo.lock`
/// 2. Create/replace `<repo_dir>/.next`
/// 3. Copy `<repo_dir>/current/repo.db` to `.next/repo.db`
/// 4. Open staged DB read-write and return handle
pub fn stageNext(
    ctx: *mere.Context,
    repo_dir: []const u8,
) !Staged {
    const allocator = ctx.allocator;

    const lock_path = std.fs.path.join(allocator, &.{ repo_dir, "repo.lock" }) catch {
        return ctx.fail(Error.OutOfMemory, repo_dir, "failed to construct lock path");
    };
    defer allocator.free(lock_path);

    const lock_file = std.Io.Dir.createFileAbsolute(path_mod.currentIo(), lock_path, .{ .truncate = false }) catch |err| {
        return ctx.fail(mapFs(err), lock_path, "failed to open repo lock file");
    };
    const lock_fd = lock_file.handle;

    switch (std.posix.errno(std.c.flock(lock_fd, std.c.LOCK.EX))) {
        .SUCCESS => {},
        else => {
            _ = std.c.close(lock_fd);
            return ctx.fail(Error.FileSystem, lock_path, "failed to acquire repo lock");
        },
    }

    errdefer {
        _ = std.c.flock(lock_fd, std.c.LOCK.UN);
        _ = std.c.close(lock_fd);
    }

    const db_result = currentDbPath(allocator, repo_dir);
    const src_db_path = db_result;
    if (src_db_path.len == 0) {
        return ctx.fail(Error.OutOfMemory, repo_dir, "failed to construct current state db path");
    }
    defer allocator.free(src_db_path);

    std.Io.Dir.accessAbsolute(path_mod.currentIo(), src_db_path, .{}) catch |err| {
        return ctx.fail(switch (err) {
            error.FileNotFound => Error.StateNotFound,
            else => mapFs(err),
        }, src_db_path, "current state database not accessible");
    };

    const state_path = stagingStatePath(allocator, repo_dir) catch {
        return ctx.fail(Error.OutOfMemory, repo_dir, "failed to construct staging state path");
    };
    errdefer allocator.free(state_path);

    deleteTreeIfExists(state_path) catch |err| {
        return ctx.fail(err, state_path, "failed to remove stale staging state");
    };

    path_mod.ensureDirExists(state_path) catch |err| {
        return ctx.fail(mapFs(err), state_path, "failed to create staging state directory");
    };
    errdefer ctx.ignore(path_mod.deleteTreeAbsolute(state_path), "removing a repository stage that failed");

    const dst_db_path = std.fs.path.join(allocator, &.{ state_path, REPO_DB_FILENAME }) catch {
        return ctx.fail(Error.OutOfMemory, repo_dir, "failed to construct destination db path");
    };
    errdefer allocator.free(dst_db_path);

    const dst_sig_path = std.fs.path.join(allocator, &.{ state_path, REPO_SIG_FILENAME }) catch {
        return ctx.fail(Error.OutOfMemory, repo_dir, "failed to construct destination sig path");
    };
    errdefer allocator.free(dst_sig_path);

    path_mod.copyFile(src_db_path, dst_db_path) catch {
        return ctx.fail(Error.FileSystem, src_db_path, "failed to copy database to staging state");
    };

    const db = RepoDB.init(ctx, dst_db_path, false) catch |err| {
        return switch (err) {
            error.OutOfMemory => ctx.fail(Error.OutOfMemory, dst_db_path, "failed to open staged database"),
            error.PermissionDenied => ctx.fail(Error.PermissionDenied, dst_db_path, "permission denied opening staged database"),
            error.InvalidInput, error.CorruptData => ctx.remapOrFail(err, Error.InvalidInput, dst_db_path, "repository database schema is outdated or invalid"),
            else => ctx.remapOrFail(err, Error.FileSystem, dst_db_path, "failed to open staged database"),
        };
    };

    return Staged{
        .ctx = ctx,
        .repo_dir = repo_dir,
        .state_path = state_path,
        .db = db,
        .db_path = dst_db_path,
        .sig_path = dst_sig_path,
        .lock_fd = lock_fd,
        .committed = false,
    };
}

/// Auto-prune old versions of a package from a database.
///
/// Keeps the `keep_count` most recent versions per (name, arch), ordered by
/// rowid descending (most recently inserted = most recent). Deletes associated
/// dependencies and provisions for pruned rows.
///
/// Returns the number of package rows deleted.
pub fn pruneOldVersions(
    db: *RepoDB,
    name: []const u8,
    arch: []const u8,
    keep_count: u32,
) (Error || RepoDB.QueryError)!u32 {
    const sqlite_db = db.db orelse return Error.FileSystem;
    const c = @import("repodb.zig").c;

    // Fetch all package IDs with their version+release for this (name, arch).
    const find_sql =
        \\SELECT id, version, release FROM packages
        \\WHERE name = ? AND arch = ?
    ;

    const find_stmt = try db.prepareStatement(find_sql);
    defer _ = c.sqlite3_finalize(find_stmt);

    _ = c.sqlite3_bind_text(find_stmt, 1, name.ptr, @intCast(name.len), c.SQLITE_STATIC);
    _ = c.sqlite3_bind_text(find_stmt, 2, arch.ptr, @intCast(arch.len), c.SQLITE_STATIC);

    const Candidate = struct {
        id: i64,
        version: []const u8,
        release: u32,
        keep: bool,
    };

    var candidates: std.ArrayList(Candidate) = .empty;
    defer {
        for (candidates.items) |cand| {
            db.ctx.allocator.free(cand.version);
        }
        candidates.deinit(db.ctx.allocator);
    }

    while (try db.nextRow(find_stmt)) {
        const pkg_id = c.sqlite3_column_int64(find_stmt, 0);
        const ver_text = c.sqlite3_column_text(find_stmt, 1);
        const rel: u32 = @intCast(c.sqlite3_column_int(find_stmt, 2));
        const version_str = if (ver_text != null) db.ctx.allocator.dupe(u8, std.mem.span(ver_text.?)) catch return Error.OutOfMemory else db.ctx.allocator.dupe(u8, "") catch return Error.OutOfMemory;
        candidates.append(db.ctx.allocator, .{
            .id = pkg_id,
            .version = version_str,
            .release = rel,
            .keep = false,
        }) catch return Error.OutOfMemory;
    }

    if (candidates.items.len <= keep_count) return 0;

    // Mark the top keep_count versions using selection (same algorithm as
    // getLatestPackagesByNameArch): find the highest version, mark it,
    // repeat keep_count times.
    var kept: u32 = 0;
    while (kept < keep_count) : (kept += 1) {
        var best_idx: ?usize = null;
        for (candidates.items, 0..) |cand, idx| {
            if (cand.keep) continue;
            if (best_idx == null) {
                best_idx = idx;
                continue;
            }
            const best = candidates.items[best_idx.?];
            const newer = try db.isNewer(
                .{ .name = name, .version = cand.version, .release = cand.release },
                .{ .name = name, .version = best.version, .release = best.release },
            );
            if (newer) best_idx = idx;
        }
        if (best_idx) |idx| {
            candidates.items[idx].keep = true;
        } else break;
    }

    // Collect IDs to delete (everything not marked keep).
    var ids_to_delete: std.ArrayList(i64) = .empty;
    defer ids_to_delete.deinit(db.ctx.allocator);

    for (candidates.items) |cand| {
        if (!cand.keep) {
            ids_to_delete.append(db.ctx.allocator, cand.id) catch return Error.OutOfMemory;
        }
    }

    if (ids_to_delete.items.len == 0) return 0;

    try db.exec("BEGIN TRANSACTION;");
    errdefer _ = c.sqlite3_exec(sqlite_db, "ROLLBACK;", null, null, null);

    for (ids_to_delete.items) |pkg_id| {
        for ([_][]const u8{
            "DELETE FROM dependencies WHERE source_package_id = ?",
            "DELETE FROM provisions WHERE package_id = ?",
            "DELETE FROM packages WHERE id = ?",
        }) |sql| {
            const stmt = try db.prepareStatement(sql);
            defer _ = c.sqlite3_finalize(stmt);
            _ = c.sqlite3_bind_int64(stmt, 1, pkg_id);
            try db.execPrepared(stmt);
        }
    }

    try db.exec("COMMIT;");

    return @intCast(ids_to_delete.items.len);
}

test "stageNextState uses .next and copies current db" {
    const th = @import("test_helpers.zig");
    const repository = @import("repository.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const repo_dir = try std.fs.path.join(test_env.ctx.allocator, &.{ test_env.path, "repo" });
    defer test_env.ctx.allocator.free(repo_dir);

    {
        var repo = try repository.Repository.init(&test_env.ctx, repo_dir, false);
        repo.deinit();
    }

    var staged = try stageNext(&test_env.ctx, repo_dir);
    defer staged.deinit();

    const staged_db_path = try std.fs.path.join(test_env.ctx.allocator, &.{ staged.state_path, REPO_DB_FILENAME });
    defer test_env.ctx.allocator.free(staged_db_path);
    try std.Io.Dir.accessAbsolute(path_mod.currentIo(), staged_db_path, .{});
}

test "stageNext says why the current database cannot be staged" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }
    const ctx = &test_env.ctx;
    const db_path = try std.fs.path.join(ctx.allocator, &.{ test_env.path, "repo", REPO_DB_FILENAME });
    defer ctx.allocator.free(db_path);
    {
        var f = try path_mod.makePathAndOpenFile(db_path);
        defer f.close(path_mod.currentIo());
        try f.writeStreamingAll(path_mod.currentIo(), "this is not a database, only text that is long enough for sqlite to read a whole database header from it and see that it is not one");
    }
    try std.testing.expectError(error.InvalidInput, stageNext(ctx, std.fs.path.dirname(db_path).?));
    try @import("errors.zig").expectExplained(ctx, error.InvalidInput, .{ .details = "file is not a database" });
}

test "Staged.commit writes db and sig to repo root" {
    const th = @import("test_helpers.zig");
    const repository = @import("repository.zig");
    const sign_mod = @import("sign.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const repo_dir = try std.fs.path.join(test_env.ctx.allocator, &.{ test_env.path, "repo" });
    defer test_env.ctx.allocator.free(repo_dir);

    {
        var repo = try repository.Repository.init(&test_env.ctx, repo_dir, false);
        repo.deinit();
    }

    const key_dir = try std.fs.path.join(test_env.ctx.allocator, &.{ test_env.path, "keys" });
    defer test_env.ctx.allocator.free(key_dir);
    try path_mod.ensureDirExists(key_dir);
    const kp = try sign_mod.generateKeyPair();
    const key_path = try std.fs.path.join(test_env.ctx.allocator, &.{ key_dir, "test.key" });
    defer test_env.ctx.allocator.free(key_path);
    try kp.secret_key.saveToFile(&test_env.ctx, key_path);
    test_env.ctx.signing_key_path = key_path;

    var staged = try stageNext(&test_env.ctx, repo_dir);
    try staged.commit();
    staged.deinit();

    const root_db = try std.fs.path.join(test_env.ctx.allocator, &.{ repo_dir, REPO_DB_FILENAME });
    defer test_env.ctx.allocator.free(root_db);
    try std.Io.Dir.accessAbsolute(path_mod.currentIo(), root_db, .{});

    const root_sig = try std.fs.path.join(test_env.ctx.allocator, &.{ repo_dir, REPO_SIG_FILENAME });
    defer test_env.ctx.allocator.free(root_sig);
    try std.Io.Dir.accessAbsolute(path_mod.currentIo(), root_sig, .{});
}

test "replaceLiveDbAndSigWithRollback restores the original db and sig pair if the second rename fails" {
    // Regression: Staged.commit used two independent, non-atomic copyFile
    // calls to publish the staged db and sig - a crash between them left a
    // mismatched pair on disk that every subsequent verify rejects (fails
    // closed, but the repo is unusable until manually re-signed). Simulates
    // the failure by pointing the new sig at a file that doesn't exist, so
    // the second rename in the swap fails, and confirms the live pair is
    // rolled back to its original content rather than left half-swapped.
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }
    const io = path_mod.currentIo();

    const live_db = try std.fs.path.join(test_env.ctx.allocator, &.{ test_env.path, "repo.db" });
    defer test_env.ctx.allocator.free(live_db);
    const live_sig = try std.fs.path.join(test_env.ctx.allocator, &.{ test_env.path, "repo.db.sig" });
    defer test_env.ctx.allocator.free(live_sig);
    const new_db = try std.fs.path.join(test_env.ctx.allocator, &.{ test_env.path, "new.db" });
    defer test_env.ctx.allocator.free(new_db);
    const missing_new_sig = try std.fs.path.join(test_env.ctx.allocator, &.{ test_env.path, "does-not-exist.sig" });
    defer test_env.ctx.allocator.free(missing_new_sig);

    {
        var f = try std.Io.Dir.createFileAbsolute(io, live_db, .{});
        try f.writeStreamingAll(io, "old-db");
        f.close(io);
    }
    {
        var f = try std.Io.Dir.createFileAbsolute(io, live_sig, .{});
        try f.writeStreamingAll(io, "old-sig");
        f.close(io);
    }
    {
        var f = try std.Io.Dir.createFileAbsolute(io, new_db, .{});
        try f.writeStreamingAll(io, "new-db");
        f.close(io);
    }
    // missing_new_sig is deliberately never created, so the second rename
    // inside replaceLiveDbAndSigWithRollback fails.

    try std.testing.expectError(
        error.FileSystem,
        replaceLiveDbAndSigWithRollback(&test_env.ctx, new_db, missing_new_sig, live_db, live_sig),
    );

    var db_buf: [16]u8 = undefined;
    var db_file = try std.Io.Dir.openFileAbsolute(io, live_db, .{});
    defer db_file.close(io);
    const db_bytes = try db_file.readPositionalAll(io, &db_buf, 0);
    try std.testing.expectEqualStrings("old-db", db_buf[0..db_bytes]);

    var sig_buf: [16]u8 = undefined;
    var sig_file = try std.Io.Dir.openFileAbsolute(io, live_sig, .{});
    defer sig_file.close(io);
    const sig_bytes = try sig_file.readPositionalAll(io, &sig_buf, 0);
    try std.testing.expectEqualStrings("old-sig", sig_buf[0..sig_bytes]);

    // The failure names the signature, and the rollback, which worked,
    // is not reported.
    const record = test_env.ctx.diagnostic_context.?;
    try std.testing.expect(record.explains(error.FileSystem));
    try std.testing.expectEqualStrings(live_sig, record.subject.?);
    try std.testing.expect(std.mem.indexOf(u8, record.details.?, "undoing it also failed") == null);
}

test "replaceLiveDbAndSigWithRollback reports an undo that failed and leaves the backup to put back" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }
    const io = path_mod.currentIo();
    const allocator = test_env.ctx.allocator;

    const live_db = try std.fs.path.join(allocator, &.{ test_env.path, "repo.db" });
    defer allocator.free(live_db);
    const live_sig = try std.fs.path.join(allocator, &.{ test_env.path, "repo.db.sig" });
    defer allocator.free(live_sig);
    const db_backup = try std.fs.path.join(allocator, &.{ test_env.path, "repo.db.bak" });
    defer allocator.free(db_backup);
    const new_db = try std.fs.path.join(allocator, &.{ test_env.path, "new.db" });
    defer allocator.free(new_db);
    const missing_new_sig = try std.fs.path.join(allocator, &.{ test_env.path, "does-not-exist.sig" });
    defer allocator.free(missing_new_sig);

    var dir = try std.Io.Dir.openDirAbsolute(io, test_env.path, .{});
    defer dir.close(io);
    try dir.writeFile(io, .{ .sub_path = "repo.db", .data = "old-db" });
    try dir.writeFile(io, .{ .sub_path = "repo.db.sig", .data = "old-sig" });
    // A non-empty directory in place of the new database is published by
    // the first rename, and the old database file cannot then be renamed
    // back over it, so undoing the failed second rename fails.
    try dir.createDirPath(io, "new.db/x");

    try std.testing.expectError(
        error.FileSystem,
        replaceLiveDbAndSigWithRollback(&test_env.ctx, new_db, missing_new_sig, live_db, live_sig),
    );

    const record = test_env.ctx.diagnostic_context.?;
    try std.testing.expect(record.explains(error.FileSystem));
    try std.testing.expectEqualStrings(live_sig, record.subject.?);
    try std.testing.expect(std.mem.indexOf(u8, record.details.?, "undoing it also failed") != null);
    const move_back = try std.fmt.allocPrint(allocator, "move {s} back to {s}", .{ db_backup, live_db });
    defer allocator.free(move_back);
    try std.testing.expect(std.mem.indexOf(u8, record.details.?, move_back) != null);
    try std.testing.expect(std.mem.indexOf(u8, record.details.?, "before publishing again") != null);

    // The previous database is still where the message says.
    const kept = try dir.readFileAlloc(io, "repo.db.bak", allocator, .limited(64));
    defer allocator.free(kept);
    try std.testing.expectEqualStrings("old-db", kept);
}

test "a rollback whose two undo steps both fail names both" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }
    var restore: Restore = .{};
    restore.record(@as(anyerror!void, error.ReadOnlyFileSystem), .{ .move_back = .{ .backup = "/r/repo.db.sig.bak", .live = "/r/repo.db.sig" } });
    restore.record(@as(anyerror!void, {}), .{ .remove = "/r/unused" });
    restore.record(@as(anyerror!void, error.ReadOnlyFileSystem), .{ .move_back = .{ .backup = "/r/repo.db.bak", .live = "/r/repo.db" } });

    try std.testing.expectEqual(error.FileSystem, restore.fail(&test_env.ctx, error.FileNotFound, "/r/repo.db", "could not publish the new database"));
    const details = test_env.ctx.diagnostic_context.?.details.?;
    try std.testing.expect(std.mem.indexOf(u8, details, "move /r/repo.db.sig.bak back to /r/repo.db.sig (ReadOnlyFileSystem), and move /r/repo.db.bak back to /r/repo.db (ReadOnlyFileSystem)") != null);
    try std.testing.expect(std.mem.indexOf(u8, details, "unused") == null);

    // With no earlier database, the undo removes the new, unsigned one.
    var unsigned: Restore = .{};
    unsigned.record(@as(anyerror!void, error.AccessDenied), .{ .remove = "/r/repo.db" });
    try std.testing.expectEqual(error.FileSystem, unsigned.fail(&test_env.ctx, error.FileNotFound, "/r/repo.db.sig", "could not publish the new signature"));
    const removal = test_env.ctx.diagnostic_context.?.details.?;
    try std.testing.expect(std.mem.indexOf(u8, removal, "remove the unsigned /r/repo.db (AccessDenied)") != null);
}

test "Staged.deinit without commit cleans up staging dir" {
    const th = @import("test_helpers.zig");
    const repository = @import("repository.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const repo_dir = try std.fs.path.join(test_env.ctx.allocator, &.{ test_env.path, "repo" });
    defer test_env.ctx.allocator.free(repo_dir);

    {
        var repo = try repository.Repository.init(&test_env.ctx, repo_dir, false);
        repo.deinit();
    }

    const staged_path = try stagingStatePath(test_env.ctx.allocator, repo_dir);
    defer test_env.ctx.allocator.free(staged_path);

    {
        var staged = try stageNext(&test_env.ctx, repo_dir);
        staged.deinit();
    }

    std.Io.Dir.accessAbsolute(path_mod.currentIo(), staged_path, .{}) catch |err| {
        try std.testing.expect(err == error.FileNotFound);
        return;
    };
    return error.TestUnexpectedResult;
}

test "pruneOldVersions removes excess versions" {
    const th = @import("test_helpers.zig");
    const repository = @import("repository.zig");
    const package = @import("package.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const repo_dir = try std.fs.path.join(test_env.ctx.allocator, &.{ test_env.path, "repo" });
    defer test_env.ctx.allocator.free(repo_dir);

    var repo = try repository.Repository.init(&test_env.ctx, repo_dir, false);
    defer repo.deinit();

    var i: u32 = 1;
    while (i <= 5) : (i += 1) {
        var pkg = package.Package.init(&test_env.ctx);
        defer pkg.deinit();
        pkg.name = try test_env.ctx.allocator.dupe(u8, "mypkg");
        const ver_str = try test_env.ctx.allocator.print("1.0.{d}", .{i});
        pkg.version = ver_str;
        pkg.release = 1;
        pkg.arch = try test_env.ctx.allocator.dupe(u8, "x86_64");
        pkg.content_hash = try test_env.ctx.allocator.dupe(u8, "deadbeef");
        pkg.archive_hash = try test_env.ctx.allocator.dupe(u8, repeat("a", 64));
        pkg.signature = try test_env.ctx.allocator.dupe(u8, "aabbccdd");
        _ = try repo.db.insertPackageTransaction(&pkg, null);
    }

    const deleted = try pruneOldVersions(repo.db, "mypkg", "x86_64", 3);
    try std.testing.expectEqual(@as(u32, 2), deleted);
}

test "pruneOldVersions does nothing when under keep count" {
    const th = @import("test_helpers.zig");
    const repository = @import("repository.zig");
    const package = @import("package.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const repo_dir = try std.fs.path.join(test_env.ctx.allocator, &.{ test_env.path, "repo" });
    defer test_env.ctx.allocator.free(repo_dir);

    var repo = try repository.Repository.init(&test_env.ctx, repo_dir, false);
    defer repo.deinit();

    var pkg1 = package.Package.init(&test_env.ctx);
    defer pkg1.deinit();
    pkg1.name = try test_env.ctx.allocator.dupe(u8, "mypkg");
    pkg1.version = try test_env.ctx.allocator.dupe(u8, "1.0.0");
    pkg1.release = 1;
    pkg1.arch = try test_env.ctx.allocator.dupe(u8, "x86_64");
    pkg1.content_hash = try test_env.ctx.allocator.dupe(u8, "deadbeef");
    pkg1.archive_hash = try test_env.ctx.allocator.dupe(u8, repeat("a", 64));
    pkg1.signature = try test_env.ctx.allocator.dupe(u8, "aabbccdd");
    _ = try repo.db.insertPackageTransaction(&pkg1, null);

    var pkg2 = package.Package.init(&test_env.ctx);
    defer pkg2.deinit();
    pkg2.name = try test_env.ctx.allocator.dupe(u8, "mypkg");
    pkg2.version = try test_env.ctx.allocator.dupe(u8, "1.0.1");
    pkg2.release = 1;
    pkg2.arch = try test_env.ctx.allocator.dupe(u8, "x86_64");
    pkg2.content_hash = try test_env.ctx.allocator.dupe(u8, "deadbeef");
    pkg2.archive_hash = try test_env.ctx.allocator.dupe(u8, repeat("b", 64));
    pkg2.signature = try test_env.ctx.allocator.dupe(u8, "aabbccdd");
    _ = try repo.db.insertPackageTransaction(&pkg2, null);

    const deleted = try pruneOldVersions(repo.db, "mypkg", "x86_64", 3);
    try std.testing.expectEqual(@as(u32, 0), deleted);
}

test "pruneOldVersions removes nothing when a version cannot be read or deleted" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }
    const ctx = &test_env.ctx;
    const c = @import("repodb.zig").c;
    const db_path = try std.fs.path.join(ctx.allocator, &.{ test_env.path, "prune.db" });
    defer ctx.allocator.free(db_path);
    var db = try RepoDB.init(ctx, db_path, false);
    defer {
        db.deinit();
        ctx.allocator.destroy(db);
    }
    const rows =
        "INSERT INTO packages (id, name, version, release, arch, signature, content_hash, archive_hash) VALUES " ++
        "(1, 'jq', '1.0', 1, 'x86_64', x'aa', 'h', 'ah'), (2, 'jq', '1.1', 1, 'x86_64', x'aa', 'h', 'ah'), (3, 'jq', '1.2', 1, 'x86_64', x'aa', 'h', 'ah');" ++
        "INSERT INTO provisions (package_id, resource, type) VALUES (1, '/bin/jq', 'bin');" ++
        "CREATE TRIGGER refuse BEFORE DELETE ON packages BEGIN SELECT RAISE(ABORT, 'refused'); END;";
    try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_exec(db.db, rows, null, null, null));

    try std.testing.expectError(error.CorruptData, pruneOldVersions(db, "jq", "x86_64", 1));
    try errors.expectExplained(ctx, error.CorruptData, .{ .subject = db_path, .details = "failed to change the repository database: refused" });
    ctx.resetDiagnostics();
    // The provision had been deleted by then, and is back.
    var provided = try db.getPackagesByProvision(ctx.allocator, "/bin/jq");
    defer {
        for (provided.items) |*pkg| pkg.deinit();
        provided.deinit(ctx.allocator);
    }
    try std.testing.expectEqual(@as(usize, 1), provided.items.len);

    try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_exec(db.db, "DROP TRIGGER refuse;", null, null, null));
    try th.breakRow(db, "packages", "3");
    try std.testing.expectError(error.CorruptData, pruneOldVersions(db, "jq", "x86_64", 2));
    try errors.expectExplained(ctx, error.CorruptData, .{ .subject = db_path, .details = th.broken_row_reason });
}
