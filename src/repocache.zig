const std = @import("std");
const mere = @import("mere.zig");
const errors = @import("errors.zig");
const Repository = @import("repository.zig").Repository;
const Package = @import("package.zig").Package;
const download = @import("download.zig");
const sign = @import("sign.zig");
const path = @import("path.zig");
const kdl = @import("kdl.zig");
const repo_history = @import("repo_history.zig");
const ui = @import("ui/mod.zig");
const hash = @import("hash.zig");
const snapshots = @import("repo_snapshot.zig");
const publish = @import("publish.zig");

/// Repository cache operations error set
///
/// Standard Errors:
/// - OutOfMemory: Memory allocation failed during cache operations
/// - FileSystem: Cache file operations failed
/// - Network: Remote repository download failed
/// - PermissionDenied: Insufficient permissions for cache operations
/// - SignatureInvalid: Cache signature verification failed
const Std = errors.StandardErrors;
pub const RepoCacheError = Std.OutOfMemory || Std.FileSystem || Std.Network || Std.PermissionDenied || Std.SignatureInvalid || Std.CorruptData;

pub const SyncOptions = struct {
    force: bool = false,
    interval_seconds: u64 = default_sync_interval_seconds,
    timeout_seconds: u32 = default_sync_timeout_seconds,
    /// Ordinary operations retain availability by falling back to a verified
    /// cache. The explicit `mere sync` operation disables this fallback.
    allow_stale_fallback: bool = true,
    /// Override current time (unix seconds) for tests.
    now: ?u64 = null,
};

const default_sync_interval_seconds: u64 = 15 * 60;
const default_sync_timeout_seconds: u32 = 30;

/// Compute the cache identity hash for a repo's trust context.
/// Returns "{name}-{hex16}" where hex16 is the first 16 characters of the
/// lowercase hex encoding of BLAKE3(sorted_fingerprints || "\0" || name).
///
/// Algorithm:
/// 1. Sort fingerprints lexicographically
/// 2. Concatenate: sorted_fp1 ++ sorted_fp2 ++ ... ++ "\0" ++ name
/// 3. BLAKE3 hash the concatenation
/// 4. Take first 16 hex characters
///
/// Caller owns returned memory.
fn computeCacheIdentity(
    allocator: std.mem.Allocator,
    name: []const u8,
    fingerprints: []const []const u8,
) ![]const u8 {
    // Make a mutable copy of the fingerprint slice for sorting
    const sorted = try allocator.alloc([]const u8, fingerprints.len);
    defer allocator.free(sorted);
    @memcpy(sorted, fingerprints);

    // Sort lexicographically
    std.mem.sort([]const u8, sorted, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lessThan);

    // Hash: sorted fingerprints concatenated, then "\0", then name
    var hasher = std.crypto.hash.Blake3.init(.{});
    for (sorted) |fp| {
        hasher.update(fp);
    }
    hasher.update("\x00");
    hasher.update(name);

    var digest: [std.crypto.hash.Blake3.digest_length]u8 = undefined;
    hasher.final(&digest);

    // Take first 8 bytes (16 hex chars)
    const hex16 = std.fmt.bytesToHex(digest[0..8].*, .lower);

    // Format as "{name}-{hex16}"
    return allocator.print("{s}-{s}", .{ name, hex16[0..16] });
}

pub const RepoCache = struct {
    /// Context for logging and allocation
    ctx: *mere.Context,
    /// The configuration name of the repository (owned)
    name: []const u8,
    /// The remote/source URL (owned)
    url: []const u8,
    /// Absolute path to the cache directory in use: `shared_dir` or
    /// `user_dir` (borrowed from one of them).
    cache_dir: []const u8,
    /// The root's cache, /mere/cache/repos/<trust-identity>, or the source
    /// directory for a local repository (owned).
    shared_dir: []const u8,
    /// The per-user cache of a user who does not own the root, once
    /// `resolveLocation` has decided one is needed (owned).
    user_dir: ?[]const u8 = null,
    /// The uid whose shared cache a per-user cache reader may trust.
    shared_owner: std.posix.uid_t = 0,
    location_resolved: bool = false,
    /// Whether this process owns `<root>/mere`, and so the shared cache.
    owns_root: bool = false,
    /// Set once a sync or fallback has chosen between shared_dir and user_dir.
    location_selected: bool = false,
    /// Whether ensureRepository may turn to the other copy when the chosen
    /// one does not open; false after a strict sync.
    allow_other_copy: bool = true,
    /// Allowlist of trusted key fingerprints for signature verification (owned)
    trusted_fingerprints: []const []const u8,
    /// The managed local Repository instance (directory, db, packages)
    repository: ?Repository,
    /// Repository priority for conflict resolution (lower number = higher priority)
    priority: u8 = 100,
    /// Whether this is a local (file://) repository
    is_local: bool = false,
    /// Automatic refresh interval in seconds (remote repos only; local repos ignore)
    sync_interval_seconds: u64 = default_sync_interval_seconds,
    /// Sync timeout in seconds (remote repos only; local repos ignore)
    sync_timeout_seconds: u32 = default_sync_timeout_seconds,

    // Additional fields for sync status, last update time, etc. can be added here.

    /// Initialize a RepoCache.
    ///
    /// This constructor takes ownership by duping all input strings.
    /// Callers must call deinit() to free all owned state.
    pub fn init(
        ctx: *mere.Context,
        name: []const u8,
        url: []const u8,
        trusted_fingerprints: []const []const u8,
        priority: u8,
    ) !RepoCache {
        const allocator = ctx.allocator;

        const owned_name = allocator.dupe(u8, name) catch return RepoCacheError.OutOfMemory;
        errdefer allocator.free(owned_name);

        const owned_url = allocator.dupe(u8, url) catch return RepoCacheError.OutOfMemory;
        errdefer allocator.free(owned_url);

        const owned_fps = dupeFingerprints(allocator, trusted_fingerprints) catch return RepoCacheError.OutOfMemory;
        errdefer freeFingerprints(allocator, owned_fps);

        const identity = computeCacheIdentity(allocator, owned_name, owned_fps) catch {
            return RepoCacheError.OutOfMemory;
        };
        defer allocator.free(identity);

        const local = std.mem.startsWith(u8, owned_url, "file://");
        const cache_dir = if (local)
            allocator.dupe(u8, owned_url["file://".len..]) catch {
                return RepoCacheError.OutOfMemory;
            }
        else
            std.fs.path.join(allocator, &.{ ctx.root_path, "mere", "cache", "repos", identity }) catch {
                return RepoCacheError.OutOfMemory;
            };
        errdefer allocator.free(cache_dir);

        return RepoCache{
            .ctx = ctx,
            .name = owned_name,
            .url = owned_url,
            .cache_dir = cache_dir,
            .shared_dir = cache_dir,
            .trusted_fingerprints = owned_fps,
            .repository = null,
            .priority = priority,
            .is_local = local,
            .sync_interval_seconds = default_sync_interval_seconds,
            .sync_timeout_seconds = default_sync_timeout_seconds,
        };
    }

    pub fn fromConfig(
        ctx: *mere.Context,
        config: *const @import("config.zig").RepoConfig,
    ) !RepoCache {
        var cache = try RepoCache.init(
            ctx,
            config.name,
            config.url,
            config.trusted_fingerprints.items,
            config.priority,
        );
        cache.sync_interval_seconds = config.sync_interval_seconds;
        cache.sync_timeout_seconds = config.sync_timeout_seconds;
        return cache;
    }

    /// Open the cached repository database, verifying it against
    /// trusted_fingerprints first. This is the single choke point every
    /// caller passes through before ever reading from the database, so it
    /// catches the case sync() itself doesn't: a repo.db that was verified
    /// at some earlier download but has been usable (and trusted) ever
    /// since with no re-check - including when sync() was skipped
    /// entirely (TTL, or the caller opted out of syncing) or fell back to
    /// stale cached metadata after a failed sync.
    pub fn ensureRepository(self: *RepoCache, loaded_keys: []const sign.LoadedKey) !void {
        if (self.repository != null) return;
        try self.resolveLocation();
        const user_dir = self.user_dir orelse return self.openRepository(loaded_keys);
        // Without a sync (`--no-sync`) nothing has chosen a copy yet.
        if (!self.location_selected) {
            self.location_selected = true;
            // With neither copy usable, never fall through to a shared copy
            // the root's owner does not hold; report the user's own instead.
            if (!try self.selectNewest(user_dir) and !self.sharedTrusted()) self.cache_dir = user_dir;
        }
        self.openRepository(loaded_keys) catch |err| {
            if (err == error.OutOfMemory) return err;
            // A strict sync stands by the copy it refreshed.
            if (!self.allow_other_copy) return err;
            // The other copy may still verify: a bad shared copy must not
            // hide a good one of the user's own, nor the reverse.
            const other = if (self.cache_dir.ptr == user_dir.ptr) self.shared_dir else user_dir;
            if (other.ptr == self.shared_dir.ptr and !self.sharedTrusted()) return err;
            const first = self.cache_dir;
            self.cache_dir = other;
            if (try candidateLastSync(self) == null) {
                self.cache_dir = first;
                return err;
            }
            self.ctx.debug("repository {s}: {s} did not open ({s}); trying {s}", .{ self.name, first, @errorName(err), other });
            return self.openRepository(loaded_keys);
        };
    }

    /// When the copy in use was last synced, in seconds since the epoch:
    /// after `ensureRepository`, the copy it opened. Null for a local
    /// repository, which is read in place, and for a copy with no record.
    pub fn syncedAt(self: *RepoCache) RepoCacheError!?u64 {
        if (self.is_local) return null;
        return readLastSync(self, self.ctx.allocator);
    }

    /// When the copy a reader would use was last synced, without opening or
    /// verifying it: for a user with a cache of their own, the newer usable
    /// copy, as `ensureRepository` chooses. Null for a local repository and
    /// when no copy is usable. It resolves the location, as every reader
    /// does first, and leaves `cache_dir` as it was.
    pub fn newestSyncedAt(self: *RepoCache) RepoCacheError!?u64 {
        if (self.is_local) return null;
        try self.resolveLocation();
        const user_dir = self.user_dir orelse return candidateLastSync(self);
        const previous = self.cache_dir;
        defer self.cache_dir = previous;
        if (!try self.selectNewest(user_dir)) return null;
        return candidateLastSync(self);
    }

    fn openRepository(self: *RepoCache, loaded_keys: []const sign.LoadedKey) !void {
        {
            var verify_result = try self.verifyCachedDb(loaded_keys);
            defer verify_result.deinit(self.ctx.allocator);

            // Open sqlite directly against the bytes just verified, rather
            // than letting it reopen cache_dir's repo.db from disk — see
            // RepoDB.initFromVerifiedBytes.
            self.repository = Repository.initFromVerifiedBytes(self.ctx, self.cache_dir, verify_result.file_bytes) catch |err| {
                const to = switch (err) {
                    error.OutOfMemory => return RepoCacheError.OutOfMemory,
                    error.PermissionDenied => RepoCacheError.PermissionDenied,
                    else => RepoCacheError.FileSystem,
                };
                const reason = self.ctx.getDiagnosticContext().details orelse @errorName(err);
                return self.ctx.failFmt(to, self.cache_dir, "failed to initialize repository: {s}", .{reason});
            };
        }
    }

    /// Pin and verify one selected snapshot (or the legacy/local flat pair)
    /// against trusted_fingerprints. Shared by ensureRepository() (every repo,
    /// every open) and syncLocal() (local repos specifically, so a bad
    /// signature is caught at sync time with a clear error rather than
    /// deferred to whenever the database is first opened).
    fn verifyCachedDb(self: *RepoCache, loaded_keys: []const sign.LoadedKey) RepoCacheError!sign.VerifyFileResult {
        const allocator = self.ctx.allocator;
        var paths = try buildRepoPaths(self, allocator);
        defer paths.deinit();

        if (self.trusted_fingerprints.len == 0) {
            return self.ctx.fail(RepoCacheError.SignatureInvalid, self.name, "no trusted fingerprints configured for repository");
        }

        self.ctx.diagnostic_context = null;
        return sign.verifyWithTrustedFingerprints(self.ctx, paths.db_path, paths.sig_path, self.trusted_fingerprints, loaded_keys) catch |err|
            return self.verificationFailure(err);
    }

    /// The error for a database whose signature did not verify. The record,
    /// if any, is the one verification made: callers clear older ones first.
    fn verificationFailure(self: *RepoCache, err: sign.SignError) RepoCacheError {
        if (err == error.OutOfMemory) return RepoCacheError.OutOfMemory;
        const details = self.ctx.getDiagnosticContext().details orelse
            return self.ctx.failFmt(RepoCacheError.SignatureInvalid, self.name, "failed to verify repository database signature: {s}", .{@errorName(err)});
        return self.ctx.fail(RepoCacheError.SignatureInvalid, self.name, details);
    }

    /// Why this repository failed with `failure`, naming what failed when
    /// that is not the repository itself. Valid until diagnostics are reset.
    pub fn failureReason(self: *const RepoCache, failure: anyerror) []const u8 {
        const reason = self.ctx.reasonFor(failure);
        const record = self.ctx.diagnostic_context orelse return reason;
        if (record.err == null or !record.explains(failure)) return reason;
        const subject = record.subject orelse return reason;
        if (std.mem.eql(u8, subject, self.name)) return reason;
        return self.ctx.getDiagArena().print("{s}: {s}", .{ subject, reason }) catch reason;
    }

    /// Deinitialize a RepoCache, cleaning up resources owned by this object.
    ///
    /// Owns name, URL, fingerprints, cache_dir, and initialized repository state.
    pub fn deinit(self: *RepoCache) void {
        if (self.repository) |*repo| {
            repo.deinit();
        }
        self.ctx.allocator.free(self.shared_dir);
        if (self.user_dir) |dir| self.ctx.allocator.free(dir);
        freeFingerprints(self.ctx.allocator, self.trusted_fingerprints);
        self.ctx.allocator.free(self.name);
        self.ctx.allocator.free(self.url);
    }

    /// Returns the cache container in use: /mere/cache/repos/<trust-identity>,
    /// a per-user copy for a user who does not own the root (see
    /// resolveLocation), or the source directory for a local repository.
    /// Not the selected snapshot.
    /// Ownership: Borrowed slice owned by RepoCache.
    pub fn cacheDir(self: RepoCache) []const u8 {
        return self.cache_dir;
    }

    /// Syncs the remote repository DB and signature into the local cache directory.
    ///
    /// Errors:
    ///   - OutOfMemory: When memory allocation fails
    ///   - FileSystem: When file operations fail
    ///   - PermissionDenied: When file permissions prevent operations
    ///   - SignatureInvalid: When the repository signature is invalid
    /// Syncs the remote repository DB and signature using a provided transfer client.
    pub fn sync(
        self: *RepoCache,
        client: download.TransferClient,
        options: SyncOptions,
        loaded_keys: []const sign.LoadedKey,
    ) !void {
        // Local repos point cache_dir directly at the source directory.
        // No download needed — just verify the signature in-place.
        if (self.is_local) {
            try self.syncLocal(loaded_keys);
            ui.emit.logFmtSeverity(self.ctx, null, .info, "verified local repository metadata for {s}", .{self.name});
            return;
        }

        try self.resolveLocation();
        // The root's owner makes a new shared directory no one else can
        // write, so readers can trust it. Anyone else left on the shared
        // cache (no home) makes it as before.
        const user_dir = self.user_dir orelse
            return self.syncInto(client, options, loaded_keys, if (self.owns_root) 0o755 else 0o1777);

        // A user who does not own the root refreshes into a cache of their
        // own, unless the root owner's copy is fresh enough to use as it is.
        self.location_selected = true;
        self.allow_other_copy = options.allow_stale_fallback;
        if (!options.force and self.sharedTrusted()) {
            self.cache_dir = self.shared_dir;
            if (try candidateFresh(self, syncNow(options), options.interval_seconds)) {
                self.ctx.debug("repository {s}: using the fresh shared cache {s}", .{ self.name, self.shared_dir });
                return;
            }
        }
        self.cache_dir = user_dir;
        return self.syncInto(client, options, loaded_keys, 0o700);
    }

    /// Refresh `cache_dir`, which this process may write.
    fn syncInto(
        self: *RepoCache,
        client: download.TransferClient,
        options: SyncOptions,
        loaded_keys: []const sign.LoadedKey,
        dir_mode: u32,
    ) !void {
        const allocator = self.ctx.allocator;
        const cache_dir = self.cache_dir;
        const now = syncNow(options);

        // Synchronize the check/download/publish sequence per repository. The
        // lock is deliberately narrower than Mere's root-wide mutation lock,
        // so searches and operations using unrelated repositories do not
        // serialize each other.
        var cache_dir_handle = path.makePathAndOpenDirMode(cache_dir, std.Io.File.Permissions.fromMode(@intCast(dir_mode))) catch |err| {
            // A home that cannot be written (HOME=/nonexistent) must not
            // hide a usable copy, any more than a lock that cannot be taken.
            if (options.allow_stale_fallback and try self.fallbackUsable()) {
                ui.emit.logFmtSeverity(self.ctx, null, .warn, "cannot refresh repo {s}: {s}; using verified cached metadata", .{ self.name, @errorName(err) });
                return;
            }
            return fileFailure(self.ctx, err, cache_dir, "open the repository cache directory");
        };
        // An existing directory keeps its mode: making one an older release
        // left 1777 private in place would drop the sticky protections over
        // whatever others left in it. Readers simply do not trust it.
        cache_dir_handle.close(path.currentIo());
        // A refresh needs the sync lock. If it cannot be taken, a cache that
        // is already verified is still good to read: failing here would hide
        // metadata the caller could have used, which is how an ordinary user
        // lost `mere search` when root had created the lock.
        const sync_lock_fd = acquireSyncLock(self) catch |err| {
            const reason = self.failureReason(err);
            if (options.allow_stale_fallback and try self.fallbackUsable()) {
                const age = try cacheAgeSeconds(self, now);
                if (age) |seconds| {
                    ui.emit.logFmtSeverity(self.ctx, null, .warn, "cannot refresh repo {s}: {s}; using verified cached metadata ({d}s old)", .{ self.name, reason, seconds });
                } else {
                    ui.emit.logFmtSeverity(self.ctx, null, .warn, "cannot refresh repo {s}: {s}; using verified cached metadata", .{ self.name, reason });
                }
                self.ctx.diagnostic_context = null;
                return;
            }
            return err;
        };
        defer releaseSyncLock(sync_lock_fd);

        // Re-check freshness after acquiring the lock: another process may
        // have completed the refresh while this caller was waiting.
        if (!options.force) {
            if (try shouldSkipSync(self, now, options.interval_seconds)) {
                // A previous publisher may have failed after switching the
                // pointer but before its fsync. A TTL hit must repair that
                // barrier instead of silently treating it as durable.
                var root = path.openExistingDir(cache_dir) catch |err| return fileFailure(self.ctx, err, cache_dir, "open the repository cache directory");
                defer root.close(path.currentIo());
                publish.syncDir(root) catch |err| return self.ctx.failFmt(mapFsAccessError(err), cache_dir, "failed to persist cached repository selection: {s}", .{@errorName(err)});
                return;
            }
        }

        // Build remote URLs (null-terminated for curl client).
        // Remote repo URLs are directory roots that contain repo.db, repo.db.sig, and packages/.
        const db_url = remoteRepoDbUrl(allocator, self.url) catch {
            return RepoCacheError.OutOfMemory;
        };
        defer allocator.free(db_url);

        const sig_url = remoteRepoSigUrl(allocator, self.url) catch {
            return RepoCacheError.OutOfMemory;
        };
        defer allocator.free(sig_url);

        // A private, unique stage contains the entire candidate pair. Nothing
        // under the legacy flat names is modified, even during migration.
        var stage = snapshots.begin(self.ctx, cache_dir) catch |err| return fileFailure(self.ctx, err, cache_dir, "prepare a repository snapshot");
        defer stage.deinit();
        var candidate = snapshots.flatSelection(self.ctx, stage.directory) catch |err| return fileFailure(self.ctx, err, stage.directory, "prepare a repository snapshot");
        defer candidate.deinit();

        const sync_result = syncDownloadAndVerify(
            self,
            client,
            db_url,
            sig_url,
            &stage,
            candidate.db_path,
            candidate.sig_path,
            options.timeout_seconds,
            loaded_keys,
        );
        if (sync_result) |_| {
            // best-effort: failing to write last_sync should not abort install
            writeLastSync(self, now) catch |err| {
                self.ctx.debug("failed to write last_sync.kdl for repo {s}: {s}", .{ self.name, @errorName(err) });
            };

            // Publication is already durable. Collection is optional cache
            // maintenance, under the same writer lock; pinned readers win.
            _ = snapshots.collect(self.ctx, cache_dir) catch |err| blk: {
                self.ctx.debug("repository snapshot cleanup incomplete for {s}: {s}", .{ self.name, @errorName(err) });
                break :blk 0;
            };
            ui.emit.logFmtSeverity(self.ctx, null, .info, "refreshed repository metadata for {s}", .{self.name});
            return;
        } else |err| {
            if (err == error.PublishedNotDurable) {
                // The selected snapshot is already live. Never disguise a
                // failed durability barrier as a stale-cache fallback success.
                return self.ctx.fail(RepoCacheError.FileSystem, self.cache_dir, "repository snapshot selected but not durable; retry sync to persist or replace the selection");
            }
            const reason = self.failureReason(err);
            if (options.allow_stale_fallback and try self.fallbackUsable()) {
                const hint = if (err == RepoCacheError.PermissionDenied)
                    " (permission denied — check ownership of cache directory)"
                else
                    "";
                const age = try cacheAgeSeconds(self, now);
                if (age) |seconds| {
                    ui.emit.logFmtSeverity(self.ctx, null, .warn, "sync failed for repo {s}: {s}{s}; using verified cached metadata ({d}s old)", .{ self.name, reason, hint, seconds });
                } else {
                    ui.emit.logFmtSeverity(self.ctx, null, .warn, "sync failed for repo {s}: {s}{s}; using verified cached metadata", .{ self.name, reason, hint });
                }
                self.ctx.diagnostic_context = null;
                return;
            }
            return err;
        }
    }

    /// Decide who refreshes this repository's metadata where (spec §9.3).
    /// The owner of `<root>/mere` publishes into the shared cache. Any other
    /// user refreshes into `~/.cache/mere/roots/<root-key>/repos/<identity>`
    /// and reads the shared cache only when that owner's directory holds it.
    fn resolveLocation(self: *RepoCache) RepoCacheError!void {
        return self.resolveLocationAs(std.os.linux.geteuid());
    }

    fn resolveLocationAs(self: *RepoCache, euid: std.posix.uid_t) RepoCacheError!void {
        if (self.location_resolved or self.is_local) return;
        const owner = try rootOwner(self.ctx) orelse {
            self.location_resolved = true;
            return;
        };
        // Root may write anywhere, and must never write into the home a
        // preserved HOME names (sudo): it keeps the shared cache.
        if (owner == euid or euid == 0) {
            self.owns_root = owner == euid;
            self.location_resolved = true;
            return;
        }
        const base = path.getDefaultMereCacheDirectory(self.ctx) catch |err| {
            if (err == error.OutOfMemory) return RepoCacheError.OutOfMemory;
            // Without a home there is nowhere of the user's own to write,
            // so the shared cache is used exactly as before.
            self.ctx.debug("repository {s}: no per-user cache ({s}); using the shared cache only", .{ self.name, @errorName(err) });
            self.location_resolved = true;
            return;
        };
        defer self.ctx.allocator.free(base);
        // An empty or relative HOME is no home either.
        if (!std.fs.path.isAbsolute(base)) {
            self.ctx.debug("repository {s}: home {s} is not absolute; using the shared cache only", .{ self.name, base });
            self.location_resolved = true;
            return;
        }
        const key = rootKey(self.ctx.allocator, self.ctx.root_path) catch return RepoCacheError.OutOfMemory;
        self.user_dir = std.fs.path.join(self.ctx.allocator, &.{ base, "roots", &key, "repos", std.fs.path.basename(self.shared_dir) }) catch
            return RepoCacheError.OutOfMemory;
        self.shared_owner = owner;
        self.location_resolved = true;
    }

    /// The shared cache is worth reading by a per-user cache reader only when
    /// the root's owner owns it and no one else can write it: metadata is
    /// verified either way, but a copy another user planted could hold back
    /// updates. A directory left writable by others is never trusted.
    fn sharedTrusted(self: *RepoCache) bool {
        const st = pathStat(self.ctx.allocator, self.shared_dir, false) catch |err| {
            self.ctx.debug("repository {s}: shared cache {s} not inspected: {s}", .{ self.name, self.shared_dir, @errorName(err) });
            return false;
        };
        const linux = std.os.linux;
        if (st.mode & linux.S.IFMT != linux.S.IFDIR or st.uid != self.shared_owner or st.mode & 0o022 != 0) return false;
        // The record of the last sync is written only after a publication,
        // so the owner's record means the owner published `current` too; one
        // left by another user while the directory was writable does not.
        const record = std.fs.path.join(self.ctx.allocator, &.{ self.shared_dir, last_sync_filename }) catch {
            self.ctx.debug("repository {s}: no memory to inspect the shared cache", .{self.name});
            return false;
        };
        defer self.ctx.allocator.free(record);
        const record_st = pathStat(self.ctx.allocator, record, false) catch |err| {
            self.ctx.debug("repository {s}: {s} not inspected: {s}", .{ self.name, record, @errorName(err) });
            return false;
        };
        if (record_st.uid != self.shared_owner) return false;
        // Nor may a `current` pointer someone else made choose the snapshot.
        // A cache from before snapshots has none, and reads the flat pair.
        const pointer = std.fs.path.join(self.ctx.allocator, &.{ self.shared_dir, "current" }) catch {
            self.ctx.debug("repository {s}: no memory to inspect the shared cache", .{self.name});
            return false;
        };
        defer self.ctx.allocator.free(pointer);
        const pointer_st = pathStat(self.ctx.allocator, pointer, false) catch |err| {
            if (err == error.FileNotFound) return true;
            self.ctx.debug("repository {s}: {s} not inspected: {s}", .{ self.name, pointer, @errorName(err) });
            return false;
        };
        return pointer_st.uid == self.shared_owner;
    }

    /// A per-user cache reader with nothing fresh to refresh from uses the
    /// newer of the two verified-looking copies.
    fn fallbackUsable(self: *RepoCache) RepoCacheError!bool {
        const user_dir = self.user_dir orelse return cacheUsable(self);
        return self.selectNewest(user_dir);
    }

    /// Point cache_dir at the newer usable copy, shared or the user's own.
    /// Returns false, leaving cache_dir alone, when neither is usable.
    fn selectNewest(self: *RepoCache, user_dir: []const u8) RepoCacheError!bool {
        const previous = self.cache_dir;
        self.cache_dir = user_dir;
        const own = try candidateLastSync(self);
        self.cache_dir = self.shared_dir;
        const shared = if (self.sharedTrusted()) try candidateLastSync(self) else null;
        if (shared) |shared_at| {
            if (own == null or shared_at > own.?) return true;
        }
        if (own != null) {
            self.cache_dir = user_dir;
            return true;
        }
        self.cache_dir = previous;
        return false;
    }

    fn invalidateRepository(self: *RepoCache) void {
        if (self.repository) |*repo| {
            repo.deinit();
            self.repository = null;
        }
    }

    /// Explicit snapshot collection, also attempted after durable refreshes.
    /// Failed publication never reaches collection and retains the old pair.
    pub fn pruneSnapshots(self: *RepoCache) RepoCacheError!usize {
        if (self.is_local) return 0;
        const lock = try acquireSyncLock(self);
        defer releaseSyncLock(lock);
        return snapshots.collect(self.ctx, self.cache_dir) catch |err| return mapFsAccessError(err);
    }

    /// Sync a local (file://) repository.
    ///
    /// There is nothing to download — cache_dir points directly at the
    /// source directory — but the signature still needs checking here.
    /// Auto-discovered dev repos (repo_sources.zig) verify before ever
    /// constructing a RepoCache, but a file:// repo declared in config.kdl
    /// reaches this path with its own trusted_fingerprints unverified.
    fn syncLocal(self: *RepoCache, loaded_keys: []const sign.LoadedKey) RepoCacheError!void {
        var verify_result = try self.verifyCachedDb(loaded_keys);
        verify_result.deinit(self.ctx.allocator);
        self.ctx.debug("local repo {s}: signature verification passed", .{self.name});
    }

    pub fn archiveCacheDir(self: *RepoCache) ![]const u8 {
        return std.fs.path.join(self.ctx.allocator, &.{ self.ctx.root_path, "mere", "cache", "packages" }) catch {
            return RepoCacheError.OutOfMemory;
        };
    }

    pub fn archiveCachePath(
        self: *RepoCache,
        pkg: *const Package,
    ) ![]const u8 {
        const archive_dir = try self.archiveCacheDir();
        defer self.ctx.allocator.free(archive_dir);
        const filename = pkg.canonicalArchiveName() catch {
            return RepoCacheError.OutOfMemory;
        };
        defer self.ctx.allocator.free(filename);
        return std.fs.path.join(self.ctx.allocator, &.{ archive_dir, filename }) catch {
            return RepoCacheError.OutOfMemory;
        };
    }

    pub fn archiveUrl(self: *RepoCache, pkg: *const Package) ![:0]const u8 {
        const archive_name = pkg.canonicalArchiveName() catch {
            return RepoCacheError.OutOfMemory;
        };
        defer self.ctx.allocator.free(archive_name);
        const archive_base_url = try self.archiveBaseUrl();
        defer self.ctx.allocator.free(archive_base_url);

        const result = self.ctx.allocator.print("{s}/{s}\x00", .{ archive_base_url, archive_name }) catch {
            return RepoCacheError.OutOfMemory;
        };
        return @ptrCast(result[0 .. result.len - 1 :0]);
    }

    pub fn ensurePackageArchiveCached(self: *RepoCache, pkg: *const Package, client: download.TransferClient) ![]u8 {
        const dest_path = try self.archiveCachePath(pkg);
        defer self.ctx.allocator.free(dest_path);

        std.Io.Dir.accessAbsolute(path.currentIo(), dest_path, .{}) catch {
            const cache_dir = try self.archiveCacheDir();
            defer self.ctx.allocator.free(cache_dir);

            path.ensureDirExists(cache_dir) catch |err| {
                return self.ctx.fail(err, cache_dir, "failed to create package cache directory");
            };

            const archive_url = try self.archiveUrl(pkg);
            defer self.ctx.allocator.free(archive_url);

            try download.downloadFile(client, self.ctx, archive_url, dest_path, download.DownloadOptions{
                .expected_hash = if (pkg.archive_hash.len > 0) pkg.archive_hash else null,
            });
        };

        return try self.ctx.allocator.dupe(u8, dest_path);
    }

    /// Resolve the base URL used for archive fetches.
    /// All repos use "<repo-url>/packages" — local repos have file:// URLs
    /// that already point at the directory containing repo.db, so
    /// "<file://...>/packages" resolves to the packages/ subdir.
    fn archiveBaseUrl(self: *RepoCache) ![]const u8 {
        const url_base = trimTrailingSlash(self.url);
        return self.ctx.allocator.print("{s}/packages", .{url_base}) catch {
            return RepoCacheError.OutOfMemory;
        };
    }
};

fn trimTrailingSlash(url: []const u8) []const u8 {
    if (url.len > 0 and url[url.len - 1] == '/') {
        return url[0 .. url.len - 1];
    }
    return url;
}

fn remoteRepoDbUrl(allocator: std.mem.Allocator, repo_url: []const u8) ![:0]u8 {
    const url_base = trimTrailingSlash(repo_url);
    return allocator.printSentinel("{s}/{s}", .{ url_base, repo_history.REPO_DB_FILENAME }, 0);
}

fn remoteRepoSigUrl(allocator: std.mem.Allocator, repo_url: []const u8) ![:0]u8 {
    const url_base = trimTrailingSlash(repo_url);
    return allocator.printSentinel("{s}/{s}", .{ url_base, repo_history.REPO_SIG_FILENAME }, 0);
}

const last_sync_filename = "last_sync.kdl";

fn lastSyncPath(self: *RepoCache) RepoCacheError![]const u8 {
    return std.fs.path.join(self.ctx.allocator, &.{ self.cache_dir, last_sync_filename }) catch {
        return RepoCacheError.OutOfMemory;
    };
}

fn readLastSync(self: *RepoCache, allocator: std.mem.Allocator) RepoCacheError!?u64 {
    const path_buf = try lastSyncPath(self);
    defer allocator.free(path_buf);

    const io = path.currentIo();
    const file = std.Io.Dir.openFileAbsolute(io, path_buf, .{}) catch |err| {
        if (err == error.FileNotFound) return null;
        return fileFailure(self.ctx, err, path_buf, "read the record of the last sync");
    };
    defer file.close(io);

    const stat = file.stat(io) catch |err| return fileFailure(self.ctx, err, path_buf, "read the record of the last sync");

    if (stat.size > 64 * 1024) {
        return null;
    }

    const buffer = allocator.alloc(u8, @intCast(stat.size)) catch {
        return RepoCacheError.OutOfMemory;
    };
    defer allocator.free(buffer);

    const bytes_read = file.readPositionalAll(io, buffer, 0) catch |err| return fileFailure(self.ctx, err, path_buf, "read the record of the last sync");
    if (bytes_read != stat.size) {
        return self.ctx.fail(RepoCacheError.FileSystem, path_buf, "the record of the last sync changed while it was read");
    }

    var nodes = kdl.parseDocument(allocator, buffer) catch {
        return null;
    };
    defer {
        for (nodes.items) |*node| node.deinit();
        nodes.deinit(allocator);
    }

    for (nodes.items) |node| {
        if (!std.mem.eql(u8, node.name, "sync")) continue;
        const at_i = node.getIntProperty("at") orelse return null;
        if (at_i < 0) return null;
        return @intCast(at_i);
    }

    return null;
}

/// The repository error for `err`, explained by the record a lower layer
/// bound to it, or else by a new one naming `subject` and the system error.
fn fileFailure(ctx: *mere.Context, err: anyerror, subject: []const u8, comptime step: []const u8) RepoCacheError {
    const to = mapFsAccessError(err);
    if (to == error.OutOfMemory) return to;
    if (ctx.diagnostic_context) |record| {
        if (record.err != null and record.explains(err)) return ctx.remap(err, to);
    }
    return ctx.failFmt(to, subject, "failed to " ++ step ++ ": {s}", .{@errorName(err)});
}

fn mapFsAccessError(err: anyerror) RepoCacheError {
    return switch (err) {
        error.OutOfMemory => RepoCacheError.OutOfMemory,
        error.AccessDenied, error.PermissionDenied, error.ReadOnlyFileSystem => RepoCacheError.PermissionDenied,
        error.CorruptData => RepoCacheError.CorruptData,
        else => RepoCacheError.FileSystem,
    };
}

fn writeLastSync(self: *RepoCache, timestamp: u64) RepoCacheError!void {
    const path_buf = try lastSyncPath(self);
    defer self.ctx.allocator.free(path_buf);

    const tmp_path = self.ctx.allocator.print("{s}.tmp", .{path_buf}) catch {
        return RepoCacheError.OutOfMemory;
    };
    defer self.ctx.allocator.free(tmp_path);

    const io = path.currentIo();
    const file = std.Io.Dir.createFileAbsolute(io, tmp_path, .{}) catch |err| return mapFsAccessError(err);
    defer file.close(io);

    const line = self.ctx.allocator.print("sync at={d}\n", .{timestamp}) catch {
        return RepoCacheError.OutOfMemory;
    };
    defer self.ctx.allocator.free(line);
    file.writeStreamingAll(io, line) catch |err| return mapFsAccessError(err);

    std.Io.Dir.renameAbsolute(tmp_path, path_buf, io) catch |err| return mapFsAccessError(err);
}

fn buildRepoPaths(self: *RepoCache, allocator: std.mem.Allocator) RepoCacheError!snapshots.Selection {
    _ = allocator;
    if (self.is_local) return snapshots.flatSelection(self.ctx, self.cache_dir) catch |err| return fileFailure(self.ctx, err, self.cache_dir, "find the repository files");
    return snapshots.select(self.ctx, self.cache_dir) catch |err| return fileFailure(self.ctx, err, self.cache_dir, "find the repository files");
}

fn cacheUsable(self: *RepoCache) RepoCacheError!bool {
    const last_sync = try readLastSync(self, self.ctx.allocator);
    if (last_sync == null) return false;

    return try cacheFilesExist(self);
}

fn cacheFilesExist(self: *RepoCache) RepoCacheError!bool {
    // A not-yet-created cache is simply unavailable, not a broken selection.
    std.Io.Dir.accessAbsolute(path.currentIo(), self.cache_dir, .{}) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return fileFailure(self.ctx, err, self.cache_dir, "examine the repository cache directory"),
    };
    var paths = try buildRepoPaths(self, self.ctx.allocator);
    defer paths.deinit();

    const db_exists = pathExists(paths.db_path) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return fileFailure(self.ctx, err, paths.db_path, "read the cached file"),
    };
    if (!db_exists) return false;

    const sig_exists = pathExists(paths.sig_path) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return fileFailure(self.ctx, err, paths.sig_path, "read the cached file"),
    };
    if (!sig_exists) return false;

    return true;
}

fn cacheAgeSeconds(self: *RepoCache, now: u64) RepoCacheError!?u64 {
    const last_sync = try readLastSync(self, self.ctx.allocator);
    if (last_sync == null or now < last_sync.?) return null;
    return now - last_sync.?;
}

fn syncNow(options: SyncOptions) u64 {
    return if (options.now) |forced| forced else @intCast(std.Io.Clock.real.now(path.currentIo()).toSeconds());
}

/// When `cache_dir` holds both files and a recorded sync, the time of that
/// sync. A copy this user cannot read is simply not a candidate, and why it
/// cannot is not recorded: the caller may be about to return another error.
fn candidateLastSync(self: *RepoCache) RepoCacheError!?u64 {
    const record = self.ctx.diagnostic_context;
    const at = readLastSync(self, self.ctx.allocator) catch |err| {
        if (err == error.OutOfMemory) return RepoCacheError.OutOfMemory;
        self.ctx.debug("repository cache {s} not usable: {s}", .{ self.cache_dir, self.ctx.reasonFor(err) });
        self.ctx.diagnostic_context = record;
        return @as(?u64, null);
    } orelse return null;
    const present = cacheFilesExist(self) catch |err| {
        if (err == error.OutOfMemory) return RepoCacheError.OutOfMemory;
        self.ctx.debug("repository cache {s} not usable: {s}", .{ self.cache_dir, self.ctx.reasonFor(err) });
        self.ctx.diagnostic_context = record;
        return @as(?u64, null);
    };
    return if (present) at else null;
}

/// Whether `cache_dir` is a usable copy synced within `interval_seconds`.
fn candidateFresh(self: *RepoCache, now: u64, interval_seconds: u64) RepoCacheError!bool {
    if (interval_seconds == 0) return false;
    const at = try candidateLastSync(self) orelse return false;
    return now >= at and now - at <= interval_seconds;
}

/// The owner of `<root>/mere`, or of the root itself before that exists;
/// null when neither can be inspected.
fn rootOwner(ctx: *mere.Context) RepoCacheError!?std.posix.uid_t {
    const mere_dir = std.fs.path.join(ctx.allocator, &.{ ctx.root_path, "mere" }) catch return RepoCacheError.OutOfMemory;
    defer ctx.allocator.free(mere_dir);
    for ([_][]const u8{ mere_dir, ctx.root_path }) |candidate| {
        return (pathStat(ctx.allocator, candidate, true) catch |err| switch (err) {
            error.OutOfMemory => return RepoCacheError.OutOfMemory,
            error.FileNotFound => continue,
            else => {
                ctx.debug("cannot inspect owner of {s}: {s}", .{ candidate, @errorName(err) });
                return null;
            },
        }).uid;
    }
    return null;
}

const PathStat = struct { uid: std.posix.uid_t, mode: u32 };

/// The owner and mode of `file_path`; `follow` decides whether a final
/// symlink is followed or itself inspected.
fn pathStat(allocator: std.mem.Allocator, file_path: []const u8, follow: bool) !PathStat {
    const linux = std.os.linux;
    const z = try allocator.dupeSentinel(u8, file_path, 0);
    defer allocator.free(z);
    var stx: linux.Statx = undefined;
    const flags: u32 = if (follow) 0 else linux.AT.SYMLINK_NOFOLLOW;
    switch (linux.errno(linux.statx(linux.AT.FDCWD, z, flags, .{ .UID = true, .MODE = true, .TYPE = true }, &stx))) {
        .SUCCESS => {},
        .NOENT, .NOTDIR => return error.FileNotFound,
        .ACCES, .PERM => return error.PermissionDenied,
        .NOMEM => return error.OutOfMemory,
        else => return error.FileSystem,
    }
    if (!stx.mask.UID or !stx.mask.MODE) return error.FileSystem;
    return .{ .uid = stx.uid, .mode = stx.mode };
}

/// Sixteen hex characters naming a root inside a user's cache, so that
/// trees selected with `--root` keep their metadata apart. The path is
/// normalized first, so `/mnt/t/` and `/mnt/t` share one cache.
fn rootKey(allocator: std.mem.Allocator, root_path: []const u8) error{OutOfMemory}![16]u8 {
    const normal = try std.fs.path.resolve(allocator, &.{root_path});
    defer allocator.free(normal);
    var digest: [std.crypto.hash.Blake3.digest_length]u8 = undefined;
    std.crypto.hash.Blake3.hash(normal, &digest, .{});
    return std.fmt.bytesToHex(digest[0..8].*, .lower);
}

fn acquireSyncLock(self: *RepoCache) RepoCacheError!std.posix.fd_t {
    const lock_path = std.fs.path.join(self.ctx.allocator, &.{ self.cache_dir, ".sync.lock" }) catch return RepoCacheError.OutOfMemory;
    defer self.ctx.allocator.free(lock_path);
    const lock_file = path.openLockFile(lock_path) catch |err| return fileFailure(self.ctx, err, lock_path, "open the repository sync lock");
    const fd = lock_file.handle;
    const locked = std.posix.errno(std.c.flock(fd, std.c.LOCK.EX));
    if (locked != .SUCCESS) {
        _ = std.c.close(fd);
        return self.ctx.failFmt(RepoCacheError.FileSystem, lock_path, "failed to take the repository sync lock: {s}", .{@tagName(locked)});
    }
    return fd;
}

fn releaseSyncLock(fd: std.posix.fd_t) void {
    _ = std.c.flock(fd, std.c.LOCK.UN);
    _ = std.c.close(fd);
}

fn shouldSkipSync(self: *RepoCache, now: u64, interval_seconds: u64) RepoCacheError!bool {
    const last_sync = try readLastSync(self, self.ctx.allocator);
    if (last_sync == null) return false;
    if (interval_seconds == 0) return false;

    if (!try cacheFilesExist(self)) return false;

    // Equal timestamps are common for immediate repeat operations. A future
    // timestamp, however, is not evidence that metadata remains fresh.
    if (now < last_sync.?) return false;
    if (now - last_sync.? <= interval_seconds) {
        return true;
    }
    return false;
}

fn dupeFingerprints(allocator: std.mem.Allocator, fps: []const []const u8) ![]const []const u8 {
    const duped = try allocator.alloc([]const u8, fps.len);
    var i: usize = 0;
    errdefer {
        for (duped[0..i]) |fp| allocator.free(fp);
        allocator.free(duped);
    }
    for (fps) |fp| {
        duped[i] = try allocator.dupe(u8, fp);
        i += 1;
    }
    return duped;
}

fn freeFingerprints(allocator: std.mem.Allocator, fps: []const []const u8) void {
    for (fps) |fp| allocator.free(fp);
    allocator.free(fps);
}

fn pathExists(path_buf: []const u8) anyerror!bool {
    const io = path.currentIo();
    const file = std.Io.Dir.openFileAbsolute(io, path_buf, .{}) catch |err| {
        return err;
    };
    file.close(io);
    return true;
}

/// Remove the downloaded database and signature that failed verification.
fn removeUnverified(ctx: *mere.Context, db_tmp: []const u8, sig_tmp: []const u8) void {
    const io = path.currentIo();
    ctx.ignore(std.Io.Dir.deleteFileAbsolute(io, db_tmp), "removing a repository database that failed verification");
    ctx.ignore(std.Io.Dir.deleteFileAbsolute(io, sig_tmp), "removing a repository signature that failed verification");
}

fn syncDownloadAndVerify(
    self: *RepoCache,
    client: download.TransferClient,
    db_url: []const u8,
    sig_url: []const u8,
    stage: *snapshots.Stage,
    db_tmp: []const u8,
    sig_tmp: []const u8,
    timeout_seconds: u32,
    loaded_keys: []const sign.LoadedKey,
) (RepoCacheError || error{PublishedNotDurable})!void {
    download.downloadFile(
        client,
        self.ctx,
        @ptrCast(db_url),
        db_tmp,
        download.DownloadOptions{ .force = true, .timeout = timeout_seconds },
    ) catch |err| {
        return mapDownloadError(self.ctx, err);
    };
    download.downloadFile(
        client,
        self.ctx,
        @ptrCast(sig_url),
        sig_tmp,
        download.DownloadOptions{ .force = true, .timeout = timeout_seconds },
    ) catch |err| {
        return mapDownloadError(self.ctx, err);
    };

    // Verify the signature on the temp DB using trusted fingerprints
    self.ctx.debug("about to verify signature with db_tmp={s}, sig_tmp={s}, trusted_fingerprints count={d}", .{ db_tmp, sig_tmp, self.trusted_fingerprints.len });

    if (self.trusted_fingerprints.len == 0) {
        removeUnverified(self.ctx, db_tmp, sig_tmp);
        return self.ctx.fail(RepoCacheError.SignatureInvalid, self.name, "no trusted fingerprints configured for repository");
    }

    self.ctx.diagnostic_context = null;
    var result = sign.verifyWithTrustedFingerprints(self.ctx, db_tmp, sig_tmp, self.trusted_fingerprints, loaded_keys) catch |err| {
        removeUnverified(self.ctx, db_tmp, sig_tmp);
        return self.verificationFailure(err);
    };
    defer result.deinit(self.ctx.allocator);
    // Persist exactly the database bytes just verified, not a later reread of
    // the download path. The stage is private until both files are verified.
    var parent = publish.openParent(db_tmp) catch |err| return fileFailure(self.ctx, err, db_tmp, "store the verified repository database");
    defer parent.close();
    _ = publish.replaceFile(self.ctx, parent.dir, parent.name, result.file_bytes, .{}) catch |err| return fileFailure(self.ctx, err, db_tmp, "store the verified repository database");
    stage.commit() catch |err| {
        if (err == error.PublishedNotDurable) {
            self.invalidateRepository();
            return error.PublishedNotDurable;
        }
        return fileFailure(self.ctx, err, self.cache_dir, "select the new repository snapshot");
    };
    self.invalidateRepository();
}

fn isLocalRepo(self: *const RepoCache) bool {
    return self.is_local;
}

/// The repository error for a failed download, still explained by the record
/// the download left.
fn mapDownloadError(ctx: *mere.Context, err: anyerror) RepoCacheError {
    return ctx.remap(err, switch (err) {
        error.OutOfMemory => RepoCacheError.OutOfMemory,
        error.Network, error.ConnectionTimeout => RepoCacheError.Network,
        error.PermissionDenied, error.AccessDenied => RepoCacheError.PermissionDenied,
        else => RepoCacheError.FileSystem,
    });
}

test "a failed repository download keeps its explanation" {
    var ctx = mere.Context.init(std.testing.allocator, null);
    defer ctx.deinit();
    const url = "https://repo.example.com/repo.db";
    ctx.recordFailure(error.ConnectionTimeout, url, "connection timeout or stalled transfer");
    const err = mapDownloadError(&ctx, error.ConnectionTimeout);
    try std.testing.expectEqual(RepoCacheError.Network, err);
    try errors.expectExplained(&ctx, err, .{ .subject = url, .details = "stalled transfer" });
}

test "remote repo urls resolve to repo.db and repo.db.sig under repo directory" {
    const db_url = try remoteRepoDbUrl(std.testing.allocator, "https://repo.example.com/core/new");
    defer std.testing.allocator.free(db_url);
    try std.testing.expectEqualStrings("https://repo.example.com/core/new/repo.db", db_url);

    const sig_url = try remoteRepoSigUrl(std.testing.allocator, "https://repo.example.com/core/new/");
    defer std.testing.allocator.free(sig_url);
    try std.testing.expectEqualStrings("https://repo.example.com/core/new/repo.db.sig", sig_url);
}

test "future last-sync timestamps do not suppress refresh" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }
    const ctx = &test_env.ctx;
    var cache = try RepoCache.init(ctx, "future", "https://repo.example.com/future", &.{}, 100);
    defer cache.deinit();
    try path.ensureDirExists(cache.cache_dir);

    const db_path = try std.fs.path.join(ctx.allocator, &.{ cache.cache_dir, repo_history.REPO_DB_FILENAME });
    defer ctx.allocator.free(db_path);
    const sig_path = try std.fs.path.join(ctx.allocator, &.{ cache.cache_dir, repo_history.REPO_SIG_FILENAME });
    defer ctx.allocator.free(sig_path);
    {
        const file = try std.Io.Dir.createFileAbsolute(path.currentIo(), db_path, .{});
        file.close(path.currentIo());
    }
    {
        const file = try std.Io.Dir.createFileAbsolute(path.currentIo(), sig_path, .{});
        file.close(path.currentIo());
    }
    try writeLastSync(&cache, 200);

    try std.testing.expect(!try shouldSkipSync(&cache, 100, 900));
    try std.testing.expect(try shouldSkipSync(&cache, 200, 900));
    try std.testing.expect(try shouldSkipSync(&cache, 250, 900));
}

test "RepoCache remote snapshots migrate flat caches, verify pairs, repair committed errors and collect safely" {
    const th = @import("test_helpers.zig");
    const faults = @import("fault_injection.zig");
    defer faults.clearForTest();
    var env = try th.createTestEnv();
    defer {
        env.cleanup();
        std.testing.allocator.destroy(env);
    }
    const ctx = &env.ctx;
    const io = path.currentIo();
    const keypair = try sign.generateKeyPair();
    const fingerprint = try keypair.public_key.fingerprint(ctx.allocator);
    defer ctx.allocator.free(fingerprint);
    const keys = [_]sign.LoadedKey{.{ .public_key = keypair.public_key, .fingerprint = fingerprint, .path = "snapshot-fixture" }};
    var cache = try RepoCache.init(ctx, "snapshot-test", "https://repo.example.com/snapshot-test", &.{fingerprint}, 100);
    defer cache.deinit();
    try path.ensureDirExists(cache.cache_dir);

    const fixture_dir = try std.fs.path.join(ctx.allocator, &.{ env.path, "fixture" });
    defer ctx.allocator.free(fixture_dir);
    {
        var repo = try Repository.init(ctx, fixture_dir, false);
        repo.deinit();
    }
    var fixture = try path.openExistingDir(fixture_dir);
    defer fixture.close(io);
    const bytes = try fixture.readFileAlloc(io, repo_history.REPO_DB_FILENAME, ctx.allocator, .limited(16 * 1024 * 1024));
    defer ctx.allocator.free(bytes);
    var digest: [32]u8 = undefined;
    std.crypto.hash.Blake3.hash(bytes, &digest, .{});
    const signature = try sign.signBytes(&keypair.secret_key.key, &digest);

    // Preserve and verify the legacy pair until a snapshot is selected.
    var legacy = try snapshots.flatSelection(ctx, cache.cache_dir);
    defer legacy.deinit();
    var root = try path.openExistingDir(cache.cache_dir);
    defer root.close(io);
    _ = try publish.replaceFile(ctx, root, repo_history.REPO_DB_FILENAME, bytes, .{});
    _ = try publish.replaceFile(ctx, root, repo_history.REPO_SIG_FILENAME, &signature, .{});
    try cache.ensureRepository(&keys);
    var dummy = th.DummyClient.init(ctx.allocator);
    defer dummy.deinit();
    const db_url = "https://repo.example.com/snapshot-test/repo.db";
    const sig_url = "https://repo.example.com/snapshot-test/repo.db.sig";
    try dummy.set(db_url, bytes);
    try dummy.set(sig_url, &signature);
    var vtable = download.TransferClient.VTable{ .download_file = th.dummy_download_file };
    const client = download.TransferClient{ .ptr = &dummy, .vtable = &vtable };
    try cache.sync(client, .{ .force = true, .now = 10, .allow_stale_fallback = false }, &keys);
    try std.testing.expect(cache.repository == null);
    var reader = try buildRepoPaths(&cache, ctx.allocator);
    var pinned = true;
    defer if (pinned) reader.deinit();
    try std.testing.expect(reader.lease != null);
    // Flat files were not replaced by publication; neither is required by a
    // snapshot-backed reader (verified bytes are SQLite's only input).
    const legacy_bytes = try root.readFileAlloc(io, repo_history.REPO_DB_FILENAME, ctx.allocator, .limited(16 * 1024 * 1024));
    defer ctx.allocator.free(legacy_bytes);
    try std.testing.expectEqualSlices(u8, bytes, legacy_bytes);
    try root.deleteFile(io, repo_history.REPO_DB_FILENAME);
    try root.deleteFile(io, repo_history.REPO_SIG_FILENAME);
    try cache.ensureRepository(&keys);
    var names = try cache.repository.?.db.getDistinctPackageNameArch(ctx.allocator);
    defer names.deinit(ctx.allocator);
    try std.testing.expectEqual(@as(usize, 0), names.items.len);

    // SQLite's application-owned user_version field makes a different, still
    // valid database revision without changing the repository schema.
    std.mem.writeInt(u32, bytes[60..64], 1, .big);
    std.crypto.hash.Blake3.hash(bytes, &digest, .{});
    const next_signature = try sign.signBytes(&keypair.secret_key.key, &digest);
    try dummy.set(db_url, bytes);
    try dummy.set(sig_url, &next_signature);
    faults.setForTest(.repository_snapshot_after_select, .fail);
    // allow_stale_fallback must not hide a committed durability error.
    try std.testing.expectError(RepoCacheError.FileSystem, cache.sync(client, .{ .force = true, .now = 11 }, &keys));
    try errors.expectExplained(ctx, RepoCacheError.FileSystem, .{});
    try std.testing.expect(cache.repository == null);
    var verified = try cache.verifyCachedDb(&keys);
    defer verified.deinit(ctx.allocator);
    try std.testing.expectEqualSlices(u8, bytes, verified.file_bytes);
    var old_verified = try sign.verifyWithTrustedFingerprints(ctx, reader.db_path, reader.sig_path, &.{fingerprint}, &keys);
    defer old_verified.deinit(ctx.allocator);
    try std.testing.expect(!std.mem.eql(u8, bytes, old_verified.file_bytes));
    try std.testing.expectEqual(@as(usize, 0), try cache.pruneSnapshots());
    reader.deinit();
    pinned = false;
    try std.testing.expectEqual(@as(usize, 1), try cache.pruneSnapshots());

    // A TTL hit repairs the pointer sync even though its timestamp is from
    // the previous revision; it must not download this deliberately bad pair.
    try dummy.set(db_url, "do-not-download");
    try dummy.set(sig_url, "bad-signature");
    publish.failNextDirectorySyncForTest();
    try std.testing.expectError(RepoCacheError.FileSystem, cache.sync(client, .{ .now = 12, .interval_seconds = 900 }, &keys));
    try errors.expectExplained(ctx, RepoCacheError.FileSystem, .{});
    try cache.sync(client, .{ .now = 12, .interval_seconds = 900 }, &keys);
    var current = try buildRepoPaths(&cache, ctx.allocator);
    defer current.deinit();
    try std.testing.expectError(RepoCacheError.SignatureInvalid, cache.sync(client, .{ .force = true, .allow_stale_fallback = false }, &keys));
    var after_bad = try buildRepoPaths(&cache, ctx.allocator);
    defer after_bad.deinit();
    try std.testing.expectEqualStrings(current.directory, after_bad.directory);
    try cache.ensureRepository(&keys);
}

test "RepoCache.sync downloads and verifies DB and signature" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }
    const ctx = &test_env.ctx;

    // Prepare dummy remote DB and signature files
    const repo_name = "testrepo";
    const db_bytes = "dummy-db-bytes";
    const remote_dir = test_env.path;
    const db_file = try std.fs.path.join(ctx.allocator, &.{ remote_dir, repo_history.REPO_DB_FILENAME });
    defer ctx.allocator.free(db_file);

    const sig_file = try std.fs.path.join(ctx.allocator, &.{ remote_dir, repo_history.REPO_SIG_FILENAME });
    defer ctx.allocator.free(sig_file);

    // Write dummy DB file
    {
        const f = try std.Io.Dir.createFileAbsolute(path.currentIo(), db_file, .{});
        try f.writeStreamingAll(path.currentIo(), db_bytes);
        f.close(path.currentIo());
    }

    // Generate keypair and sign the DB
    const secret_key_path = try std.fs.path.join(ctx.allocator, &.{ remote_dir, "repo.key" });
    defer ctx.allocator.free(secret_key_path);
    const keypair = try sign.generateKeyPair();
    try keypair.secret_key.saveToFile(ctx, secret_key_path);

    // Store the public key in user keys directory so verifyWithTrustedFingerprints can find it
    const user_keys_dir = try std.fs.path.join(ctx.allocator, &.{ test_env.path, ".mere", "keys" });
    defer ctx.allocator.free(user_keys_dir);
    try path.ensureDirExists(user_keys_dir);

    const pubkey_path = try std.fs.path.join(ctx.allocator, &.{ user_keys_dir, "testrepo.pub" });
    defer ctx.allocator.free(pubkey_path);
    try keypair.public_key.saveToFile(ctx, pubkey_path);

    // Compute fingerprint for the trusted fingerprints list
    const fingerprint = try keypair.public_key.fingerprint(ctx.allocator);
    defer ctx.allocator.free(fingerprint);

    // Set the signing key path in the context to ensure the correct key is used
    ctx.signing_key_path = secret_key_path;
    _ = try sign.writeSignatureFileWithResolver(ctx, db_file, sig_file, null, null);

    // Use file:// URL for the remote
    const url = try ctx.allocator.printSentinel("file://{s}", .{remote_dir}, 0);
    defer ctx.allocator.free(url);

    // Construct RepoCache with trusted fingerprint
    const trusted_fps = [_][]const u8{fingerprint};
    var repocache = try RepoCache.init(
        ctx,
        repo_name,
        url,
        &trusted_fps,
        100, // default priority
    );
    defer repocache.deinit();

    // For local repos, cache_dir should point directly at the source directory
    try std.testing.expect(repocache.is_local);
    try std.testing.expectEqualStrings(remote_dir, repocache.cacheDir());

    // Run sync (for local repos, this verifies the signature in-place)
    var http_client = try download.HttpTransferClient.init(ctx, "mere");
    defer download.HttpTransferClient.cleanupFn(ctx, http_client);
    const client = http_client.client();
    var loaded_keys = try sign.loadAllKeys(ctx);
    defer {
        for (loaded_keys.items) |*key| key.deinit(ctx.allocator);
        loaded_keys.deinit(ctx.allocator);
    }
    try repocache.sync(client, .{}, loaded_keys.items);

    // Check that the DB and signature exist in the cache directory (which is the source dir)
    const cache_dir = repocache.cacheDir();

    var cache_dir_handle = try path.makePathAndOpenDir(cache_dir);
    defer cache_dir_handle.close(path.currentIo());

    var db_exists = true;
    cache_dir_handle.access(path.currentIo(), repo_history.REPO_DB_FILENAME, .{}) catch {
        db_exists = false;
    };
    try std.testing.expect(db_exists);

    var sig_exists = true;
    cache_dir_handle.access(path.currentIo(), repo_history.REPO_SIG_FILENAME, .{}) catch {
        sig_exists = false;
    };
    try std.testing.expect(sig_exists);
}

// Regression: a file:// repo declared in config.kdl (as opposed to an
// auto-discovered dev repo, which verifies before ever constructing a
// RepoCache) previously skipped signature verification entirely - sync()
// on a local repo was a no-op. A repo.db signed with a key that isn't in
// the configured trusted_fingerprints must be rejected.
test "RepoCache.sync rejects a local repo signed with an untrusted key" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }
    const ctx = &test_env.ctx;

    const remote_dir = test_env.path;
    const db_file = try std.fs.path.join(ctx.allocator, &.{ remote_dir, repo_history.REPO_DB_FILENAME });
    defer ctx.allocator.free(db_file);
    const sig_file = try std.fs.path.join(ctx.allocator, &.{ remote_dir, repo_history.REPO_SIG_FILENAME });
    defer ctx.allocator.free(sig_file);

    {
        const f = try std.Io.Dir.createFileAbsolute(path.currentIo(), db_file, .{});
        try f.writeStreamingAll(path.currentIo(), "dummy-db-bytes");
        f.close(path.currentIo());
    }

    // Sign with a DIFFERENT key than the one the repo config trusts -
    // simulating an attacker (or a stale/misconfigured mirror) serving a
    // repo.db that isn't actually signed by a key this config trusts.
    const attacker_key_path = try std.fs.path.join(ctx.allocator, &.{ remote_dir, "attacker.key" });
    defer ctx.allocator.free(attacker_key_path);
    const attacker_keypair = try sign.generateKeyPair();
    try attacker_keypair.secret_key.saveToFile(ctx, attacker_key_path);
    ctx.signing_key_path = attacker_key_path;
    _ = try sign.writeSignatureFileWithResolver(ctx, db_file, sig_file, null, null);

    // The trusted fingerprint belongs to a completely different key.
    const trusted_keypair = try sign.generateKeyPair();
    const trusted_fingerprint = try trusted_keypair.public_key.fingerprint(ctx.allocator);
    defer ctx.allocator.free(trusted_fingerprint);

    const url = try ctx.allocator.printSentinel("file://{s}", .{remote_dir}, 0);
    defer ctx.allocator.free(url);

    const trusted_fps = [_][]const u8{trusted_fingerprint};
    var repocache = try RepoCache.init(ctx, "testrepo", url, &trusted_fps, 100);
    defer repocache.deinit();
    try std.testing.expect(repocache.is_local);

    var http_client = try download.HttpTransferClient.init(ctx, "mere");
    defer download.HttpTransferClient.cleanupFn(ctx, http_client);
    const client = http_client.client();
    var loaded_keys = try sign.loadAllKeys(ctx);
    defer {
        for (loaded_keys.items) |*key| key.deinit(ctx.allocator);
        loaded_keys.deinit(ctx.allocator);
    }

    try std.testing.expectError(RepoCacheError.SignatureInvalid, repocache.sync(client, .{}, loaded_keys.items));
}

// Regression: previously, a repo.db already sitting in cache_dir from an
// earlier sync was trusted forever afterward with no re-check -
// ensureRepository() just opened it. Tampering with the cached file after
// it was verified (a local attacker, or on-disk corruption) went
// undetected on every subsequent use as long as sync() itself didn't run
// again (TTL not expired, or the caller opted out of syncing).
// ensureRepository() must now re-verify every time it actually opens the
// database (i.e. whenever self.repository is not already held open).
test "ensureRepository rejects a cached db that was tampered with after being verified" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }
    const ctx = &test_env.ctx;
    const allocator = ctx.allocator;

    const keypair = try sign.generateKeyPair();
    const key_path = try std.fs.path.join(allocator, &.{ test_env.path, "repo.key" });
    defer allocator.free(key_path);
    try keypair.secret_key.saveToFile(ctx, key_path);
    const trusted_fingerprint = try keypair.public_key.fingerprint(allocator);
    defer allocator.free(trusted_fingerprint);
    const trusted_fps = [_][]const u8{trusted_fingerprint};

    // The public key must be discoverable by loadAllKeys() so
    // verifyWithTrustedFingerprints can match it against the fingerprint.
    const user_keys_dir = try std.fs.path.join(allocator, &.{ test_env.path, ".mere", "keys" });
    defer allocator.free(user_keys_dir);
    try path.ensureDirExists(user_keys_dir);
    const pubkey_path = try std.fs.path.join(allocator, &.{ user_keys_dir, "testrepo.pub" });
    defer allocator.free(pubkey_path);
    try keypair.public_key.saveToFile(ctx, pubkey_path);

    // Use RepoCache's own computed cache_dir rather than guessing the path -
    // it's derived from a hash of name+fingerprints.
    var probe = try RepoCache.init(ctx, "testrepo", "https://repo.example.com", &trusted_fps, 100);
    const cache_dir = try allocator.dupe(u8, probe.cacheDir());
    defer allocator.free(cache_dir);
    probe.deinit();

    try path.ensureDirExists(cache_dir);
    const db_file = try std.fs.path.join(allocator, &.{ cache_dir, repo_history.REPO_DB_FILENAME });
    defer allocator.free(db_file);
    const sig_file = try std.fs.path.join(allocator, &.{ cache_dir, repo_history.REPO_SIG_FILENAME });
    defer allocator.free(sig_file);

    // Simulate a repo.db already cached from an earlier successful sync.
    {
        const f = try std.Io.Dir.createFileAbsolute(path.currentIo(), db_file, .{});
        try f.writeStreamingAll(path.currentIo(), "original-trusted-db-bytes");
        f.close(path.currentIo());
    }
    ctx.signing_key_path = key_path;
    _ = try sign.writeSignatureFileWithResolver(ctx, db_file, sig_file, null, null);

    var loaded_keys = try sign.loadAllKeys(ctx);
    defer {
        for (loaded_keys.items) |*key| key.deinit(ctx.allocator);
        loaded_keys.deinit(ctx.allocator);
    }

    // A fresh RepoCache (self.repository == null) pointing at the
    // already-cached, still-untampered db opens cleanly.
    {
        var repocache = try RepoCache.init(ctx, "testrepo", "https://repo.example.com", &trusted_fps, 100);
        defer repocache.deinit();
        try repocache.ensureRepository(loaded_keys.items);
    }

    // Now tamper with the cached db in place - no sync() involved, just
    // direct on-disk modification (a local attacker, or corruption).
    {
        const f = try std.Io.Dir.openFileAbsolute(path.currentIo(), db_file, .{ .mode = .write_only });
        try f.writePositionalAll(path.currentIo(), "tampered-bytes-appended", 26);
        f.close(path.currentIo());
    }

    // A second, fresh RepoCache instance (simulating the next mere
    // invocation) must reject the now-tampered cached db.
    {
        var repocache = try RepoCache.init(ctx, "testrepo", "https://repo.example.com", &trusted_fps, 100);
        defer repocache.deinit();
        try std.testing.expectError(RepoCacheError.SignatureInvalid, repocache.ensureRepository(loaded_keys.items));
    }
}

test "writeLastSync reports permission denied for read-only cache dir" {
    if (std.os.linux.geteuid() == 0) return error.SkipZigTest;

    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }
    const ctx = &test_env.ctx;
    const allocator = ctx.allocator;

    const cache_dir = try std.fs.path.join(allocator, &.{ test_env.path, "readonly-cache" });
    defer allocator.free(cache_dir);
    try path.ensureDirExists(cache_dir);

    var cache_dir_handle = try path.openExistingDir(cache_dir);
    defer cache_dir_handle.close(path.currentIo());
    try cache_dir_handle.setPermissions(path.currentIo(), .fromMode(0o555));
    defer cache_dir_handle.setPermissions(path.currentIo(), .fromMode(0o755)) catch {};

    const repo_url = try allocator.print("file://{s}", .{cache_dir});
    defer allocator.free(repo_url);
    const no_fps = [_][]const u8{};
    var cache = try RepoCache.init(ctx, "readonly-repo", repo_url, &no_fps, 100);
    defer cache.deinit();

    try std.testing.expectError(RepoCacheError.PermissionDenied, writeLastSync(&cache, 12345));
}

fn syncFixture(test_env: anytype, name: []const u8) !RepoCache {
    const ctx = &test_env.ctx;
    const url = try ctx.allocator.print("https://example.invalid/{s}", .{name});
    defer ctx.allocator.free(url);
    const no_fps = [_][]const u8{};
    return RepoCache.init(ctx, name, url, &no_fps, 100);
}

fn writeLockFile(dir: []const u8, mode: u32) !void {
    const lock_path = try std.fs.path.join(std.testing.allocator, &.{ dir, ".sync.lock" });
    defer std.testing.allocator.free(lock_path);
    const created = try std.Io.Dir.createFileAbsolute(path.currentIo(), lock_path, .{ .truncate = false });
    defer created.close(path.currentIo());
    try created.setPermissions(path.currentIo(), .fromMode(@intCast(mode)));
}

// #89: root creates .sync.lock mode 0644. Another user must still be able to take
// it, because flock needs no write access.
test "acquireSyncLock works when the lock file is not writable by this user" {
    if (std.os.linux.geteuid() == 0) return error.SkipZigTest;

    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    var cache = try syncFixture(test_env, "shared-repo");
    defer cache.deinit();
    try path.ensureDirExists(cache.cacheDir());
    try writeLockFile(cache.cacheDir(), 0o444);

    const fd = try acquireSyncLock(&cache);
    releaseSyncLock(fd);
}

// #89: a lock the user cannot take must not hide a cache they can read. This is
// the case `mere search` hit: repository "unavailable (PermissionDenied)" even
// though verified metadata was sitting in the cache and `--no-sync` used it.
test "sync falls back to usable cached metadata when the sync lock cannot be taken" {
    if (std.os.linux.geteuid() == 0) return error.SkipZigTest;

    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }
    const ctx = &test_env.ctx;

    var cache = try syncFixture(test_env, "stale-ok");
    defer cache.deinit();
    const cache_dir = cache.cacheDir();
    try path.ensureDirExists(cache_dir);

    // A cache that looks usable: both files present and a recorded sync.
    for ([_][]const u8{ repo_history.REPO_DB_FILENAME, repo_history.REPO_SIG_FILENAME }) |file_name| {
        const file_path = try std.fs.path.join(ctx.allocator, &.{ cache_dir, file_name });
        defer ctx.allocator.free(file_path);
        const f = try std.Io.Dir.createFileAbsolute(path.currentIo(), file_path, .{});
        defer f.close(path.currentIo());
        try f.writeStreamingAll(path.currentIo(), "cached");
    }
    try writeLastSync(&cache, 1_000);

    // The lock exists but this user cannot open it at all.
    try writeLockFile(cache_dir, 0o000);

    var http_client = try download.HttpTransferClient.init(ctx, "mere");
    defer download.HttpTransferClient.cleanupFn(ctx, http_client);
    const client = http_client.client();
    var loaded_keys = try sign.loadAllKeys(ctx);
    defer {
        for (loaded_keys.items) |*key| key.deinit(ctx.allocator);
        loaded_keys.deinit(ctx.allocator);
    }

    // interval 0 forces a refresh attempt, which would need the lock.
    try cache.sync(client, .{ .interval_seconds = 0 }, loaded_keys.items);
}

test "sync still fails when the lock cannot be taken and there is no usable cache" {
    if (std.os.linux.geteuid() == 0) return error.SkipZigTest;

    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }
    const ctx = &test_env.ctx;

    var cache = try syncFixture(test_env, "no-cache");
    defer cache.deinit();
    try path.ensureDirExists(cache.cacheDir());
    try writeLockFile(cache.cacheDir(), 0o000);

    var http_client = try download.HttpTransferClient.init(ctx, "mere");
    defer download.HttpTransferClient.cleanupFn(ctx, http_client);
    const client = http_client.client();
    var loaded_keys = try sign.loadAllKeys(ctx);
    defer {
        for (loaded_keys.items) |*key| key.deinit(ctx.allocator);
        loaded_keys.deinit(ctx.allocator);
    }

    // Nothing to fall back to: this must still report the permission problem.
    try std.testing.expectError(
        RepoCacheError.PermissionDenied,
        cache.sync(client, .{ .interval_seconds = 0 }, loaded_keys.items),
    );
    try errors.expectExplained(ctx, error.PermissionDenied, .{ .subject = ".sync.lock", .details = "AccessDenied" });
}

/// A signed, empty repository served by a dummy client, for the per-user
/// cache tests (#94). A real second uid needs root, so these tests make a
/// RepoCache act as a user who does not own the root by setting the fields
/// `resolveLocation` would.
const UserCacheFixture = struct {
    const th = @import("test_helpers.zig");
    const db_url = "https://repo.example.com/shared/repo.db";
    const sig_url = "https://repo.example.com/shared/repo.db.sig";

    env: *th.TestEnv,
    fingerprint: []const u8,
    keys: [1]sign.LoadedKey,
    bytes: []u8,
    signature: [64]u8,
    dummy: th.DummyClient,
    vtable: download.TransferClient.VTable = .{ .download_file = th.dummy_download_file },

    fn init(self: *UserCacheFixture) !void {
        self.env = try th.createTestEnv();
        const ctx = &self.env.ctx;
        const keypair = try sign.generateKeyPair();
        self.fingerprint = try keypair.public_key.fingerprint(ctx.allocator);
        self.keys = .{.{ .public_key = keypair.public_key, .fingerprint = self.fingerprint, .path = "user-cache-fixture" }};
        const fixture_dir = try std.fs.path.join(ctx.allocator, &.{ self.env.path, "fixture" });
        defer ctx.allocator.free(fixture_dir);
        {
            var repo = try Repository.init(ctx, fixture_dir, false);
            repo.deinit();
        }
        var fixture = try path.openExistingDir(fixture_dir);
        defer fixture.close(path.currentIo());
        self.bytes = try fixture.readFileAlloc(path.currentIo(), repo_history.REPO_DB_FILENAME, ctx.allocator, .limited(16 * 1024 * 1024));
        var digest: [32]u8 = undefined;
        std.crypto.hash.Blake3.hash(self.bytes, &digest, .{});
        self.signature = try sign.signBytes(&keypair.secret_key.key, &digest);
        self.dummy = th.DummyClient.init(ctx.allocator);
        self.vtable = .{ .download_file = th.dummy_download_file };
    }

    fn deinit(self: *UserCacheFixture) void {
        const allocator = self.env.ctx.allocator;
        self.dummy.deinit();
        allocator.free(self.bytes);
        allocator.free(self.fingerprint);
        self.env.cleanup();
        std.testing.allocator.destroy(self.env);
    }

    fn serve(self: *UserCacheFixture) !void {
        try self.dummy.set(db_url, self.bytes);
        try self.dummy.set(sig_url, &self.signature);
    }

    fn client(self: *UserCacheFixture) download.TransferClient {
        return .{ .ptr = @ptrCast(&self.dummy), .vtable = &self.vtable };
    }

    /// A cache acting for the root's owner: the shared cache, as today.
    fn ownerCache(self: *UserCacheFixture) !RepoCache {
        return RepoCache.init(&self.env.ctx, "shared", "https://repo.example.com/shared", &.{self.fingerprint}, 100);
    }

    /// A cache acting for another user. The shared cache counts as the
    /// root owner's only when `shared_trusted`.
    fn userCache(self: *UserCacheFixture, shared_trusted: bool) !RepoCache {
        const ctx = &self.env.ctx;
        var cache = try self.ownerCache();
        errdefer cache.deinit();
        cache.user_dir = try std.fs.path.join(ctx.allocator, &.{ self.env.path, "home-cache", std.fs.path.basename(cache.shared_dir) });
        const euid = std.os.linux.geteuid();
        cache.shared_owner = if (shared_trusted) euid else euid +% 1;
        cache.location_resolved = true;
        return cache;
    }
};

fn expectMissing(dir: []const u8) !void {
    std.Io.Dir.accessAbsolute(path.currentIo(), dir, .{}) catch |err| {
        try std.testing.expectEqual(error.FileNotFound, err);
        return;
    };
    return error.TestUnexpectedResult;
}

test "resolveLocation keeps the shared cache for the root's owner" {
    var f: UserCacheFixture = undefined;
    try f.init();
    defer f.deinit();
    var cache = try f.ownerCache();
    defer cache.deinit();
    try cache.resolveLocation();
    try std.testing.expect(cache.user_dir == null);
    try std.testing.expect(cache.location_resolved);
    try std.testing.expect(cache.owns_root);

    // A new shared directory is one no one else can add to.
    try f.serve();
    try cache.sync(f.client(), .{ .now = 100 }, &f.keys);
    const st = try pathStat(f.env.ctx.allocator, cache.shared_dir, false);
    try std.testing.expectEqual(@as(u32, 0), st.mode & 0o7022);
}

test "rootKey keeps roots apart and is stable" {
    const a = std.testing.allocator;
    try std.testing.expectEqualSlices(u8, &try rootKey(a, "/"), &try rootKey(a, "/"));
    try std.testing.expectEqualSlices(u8, &try rootKey(a, "/mnt/target"), &try rootKey(a, "/mnt/target/"));
    try std.testing.expectEqualSlices(u8, &try rootKey(a, "/mnt/target"), &try rootKey(a, "/mnt/./x/../target"));
    try std.testing.expect(!std.mem.eql(u8, &try rootKey(a, "/"), &try rootKey(a, "/mnt/target")));
}

test "a user who does not own the root refreshes into their own cache" {
    var f: UserCacheFixture = undefined;
    try f.init();
    defer f.deinit();
    try f.serve();
    var cache = try f.userCache(true);
    defer cache.deinit();

    try cache.sync(f.client(), .{ .now = 100 }, &f.keys);
    try std.testing.expectEqualStrings(cache.user_dir.?, cache.cache_dir);
    try expectMissing(cache.shared_dir);
    try cache.ensureRepository(&f.keys);
    try std.testing.expectEqualStrings(cache.user_dir.?, cache.cache_dir);
}

test "newestSyncedAt reads the copy a user would use, and moves nothing" {
    var f: UserCacheFixture = undefined;
    try f.init();
    defer f.deinit();
    try f.serve();

    var cache = try f.userCache(true);
    defer cache.deinit();
    // Nothing synced anywhere yet.
    try std.testing.expectEqual(@as(?u64, null), try cache.newestSyncedAt());

    // The owner's shared copy at 100, then the user's own at 200.
    {
        var owner = try f.ownerCache();
        defer owner.deinit();
        try owner.sync(f.client(), .{ .now = 100 }, &f.keys);
    }
    try std.testing.expectEqual(@as(?u64, 100), try cache.newestSyncedAt());
    // A shared copy the root's owner does not hold is not read.
    {
        var untrusting = try f.userCache(false);
        defer untrusting.deinit();
        try std.testing.expectEqual(@as(?u64, null), try untrusting.newestSyncedAt());
    }
    try cache.sync(f.client(), .{ .now = 200, .interval_seconds = 0 }, &f.keys);
    try std.testing.expectEqualStrings(cache.user_dir.?, cache.cache_dir);

    var fresh = try f.userCache(true);
    defer fresh.deinit();
    const before = fresh.cache_dir;
    try std.testing.expectEqual(@as(?u64, 200), try fresh.newestSyncedAt());
    try std.testing.expectEqual(before.ptr, fresh.cache_dir.ptr);
}

test "a user reads a fresh shared cache without downloading" {
    var f: UserCacheFixture = undefined;
    try f.init();
    defer f.deinit();
    try f.serve();
    {
        var owner = try f.ownerCache();
        defer owner.deinit();
        try owner.sync(f.client(), .{ .now = 100 }, &f.keys);
    }
    // Nothing is served now: a download would fail the sync.
    f.dummy.deinit();
    f.dummy = UserCacheFixture.th.DummyClient.init(f.env.ctx.allocator);

    var cache = try f.userCache(true);
    defer cache.deinit();
    try cache.sync(f.client(), .{ .now = 150, .interval_seconds = 900 }, &f.keys);
    try std.testing.expectEqualStrings(cache.shared_dir, cache.cache_dir);
    try expectMissing(cache.user_dir.?);
    try cache.ensureRepository(&f.keys);
}

test "a user ignores a shared cache the root's owner does not own" {
    var f: UserCacheFixture = undefined;
    try f.init();
    defer f.deinit();
    try f.serve();
    {
        var owner = try f.ownerCache();
        defer owner.deinit();
        try owner.sync(f.client(), .{ .now = 100 }, &f.keys);
    }
    f.dummy.deinit();
    f.dummy = UserCacheFixture.th.DummyClient.init(f.env.ctx.allocator);

    var cache = try f.userCache(false);
    defer cache.deinit();
    // Fresh as it is, the shared copy is not used, and the failed refresh
    // has nothing of the user's own to fall back to.
    if (cache.sync(f.client(), .{ .now = 150, .interval_seconds = 900 }, &f.keys)) |_| {
        return error.TestUnexpectedResult;
    } else |_| {}
    try std.testing.expectEqualStrings(cache.user_dir.?, cache.cache_dir);
}

test "a failed refresh falls back to the newer of the shared and own caches" {
    var f: UserCacheFixture = undefined;
    try f.init();
    defer f.deinit();
    try f.serve();
    {
        var mine = try f.userCache(true);
        defer mine.deinit();
        try mine.sync(f.client(), .{ .now = 100, .force = true }, &f.keys);
    }
    {
        var owner = try f.ownerCache();
        defer owner.deinit();
        try owner.sync(f.client(), .{ .now = 200 }, &f.keys);
    }
    f.dummy.deinit();
    f.dummy = UserCacheFixture.th.DummyClient.init(f.env.ctx.allocator);

    // Both copies are stale at 5000, the refresh fails, the shared is newer.
    var cache = try f.userCache(true);
    defer cache.deinit();
    try cache.sync(f.client(), .{ .now = 5000, .interval_seconds = 900 }, &f.keys);
    try std.testing.expectEqualStrings(cache.shared_dir, cache.cache_dir);

    // Strict sync never falls back.
    var strict = try f.userCache(true);
    defer strict.deinit();
    if (strict.sync(f.client(), .{ .now = 5000, .force = true, .allow_stale_fallback = false }, &f.keys)) |_| {
        return error.TestUnexpectedResult;
    } else |_| {}
}

test "without a sync a user reads the newer copy, and the other when it fails" {
    var f: UserCacheFixture = undefined;
    try f.init();
    defer f.deinit();
    try f.serve();
    {
        var owner = try f.ownerCache();
        defer owner.deinit();
        try owner.sync(f.client(), .{ .now = 100 }, &f.keys);
    }
    {
        var mine = try f.userCache(true);
        defer mine.deinit();
        try mine.sync(f.client(), .{ .now = 200, .force = true }, &f.keys);
    }
    {
        var cache = try f.userCache(true);
        defer cache.deinit();
        try cache.ensureRepository(&f.keys);
        try std.testing.expectEqualStrings(cache.user_dir.?, cache.cache_dir);
    }

    // A newer but unverifiable copy of the user's own must not hide the
    // shared one.
    var cache = try f.userCache(true);
    defer cache.deinit();
    const user_dir = cache.user_dir.?;
    var dir = try path.openExistingDir(user_dir);
    defer dir.close(path.currentIo());
    // Drop the snapshot pointer so the legacy flat pair below is selected.
    try dir.deleteFile(path.currentIo(), "current");
    _ = try publish.replaceFile(cache.ctx, dir, repo_history.REPO_DB_FILENAME, "not a database", .{});
    _ = try publish.replaceFile(cache.ctx, dir, repo_history.REPO_SIG_FILENAME, "not a signature", .{});
    cache.cache_dir = user_dir;
    try writeLastSync(&cache, 300);
    cache.cache_dir = cache.shared_dir;
    try cache.ensureRepository(&f.keys);
    try std.testing.expectEqualStrings(cache.shared_dir, cache.cache_dir);
}

test "resolveLocation gives another user a cache under their home, keyed by root" {
    var f: UserCacheFixture = undefined;
    try f.init();
    defer f.deinit();
    const ctx = &f.env.ctx;
    const other = std.os.linux.geteuid() +% 1;
    {
        var cache = try f.ownerCache();
        defer cache.deinit();
        try cache.resolveLocationAs(if (other == 0) 2 else other);
        const key = try rootKey(ctx.allocator, ctx.root_path);
        const expected = try std.fs.path.join(ctx.allocator, &.{ f.env.path, ".cache", "mere", "roots", &key, "repos", std.fs.path.basename(cache.shared_dir) });
        defer ctx.allocator.free(expected);
        try std.testing.expectEqualStrings(expected, cache.user_dir.?);
        try std.testing.expectEqual(std.os.linux.geteuid(), cache.shared_owner);
    }
    {
        // Root keeps the shared cache whatever HOME says.
        var cache = try f.ownerCache();
        defer cache.deinit();
        try cache.resolveLocationAs(0);
        try std.testing.expect(cache.user_dir == null);
    }
    // An empty or relative HOME is no home.
    for ([_][]const u8{ "relative-home", "" }) |home| {
        ctx.home_dir = home;
        defer ctx.home_dir = f.env.path;
        var cache = try f.ownerCache();
        defer cache.deinit();
        try cache.resolveLocationAs(if (other == 0) 2 else other);
        try std.testing.expect(cache.user_dir == null);
    }
}

test "a shared cache others can write is not trusted, and the owner leaves its mode" {
    var f: UserCacheFixture = undefined;
    try f.init();
    defer f.deinit();
    try f.serve();
    var owner = try f.ownerCache();
    defer owner.deinit();
    try owner.sync(f.client(), .{ .now = 100 }, &f.keys);

    var cache = try f.userCache(true);
    defer cache.deinit();
    try std.testing.expect(cache.sharedTrusted());
    {
        // As an older release left it.
        var dir = try path.openExistingDir(cache.shared_dir);
        defer dir.close(path.currentIo());
        try dir.setPermissions(path.currentIo(), .fromMode(0o1777));
    }
    try std.testing.expect(!cache.sharedTrusted());
    // Tightening it in place would drop the sticky protections over what
    // others may have left in it, so the owner's refresh leaves the mode.
    try owner.sync(f.client(), .{ .now = 200, .force = true }, &f.keys);
    try std.testing.expect(!cache.sharedTrusted());
    const st = try pathStat(f.env.ctx.allocator, cache.shared_dir, false);
    try std.testing.expectEqual(@as(u32, 0o1777), st.mode & 0o7777);
}

test "a user whose cache cannot be made still reads a stale trusted shared copy" {
    if (std.os.linux.geteuid() == 0) return error.SkipZigTest;
    var f: UserCacheFixture = undefined;
    try f.init();
    defer f.deinit();
    try f.serve();
    {
        var owner = try f.ownerCache();
        defer owner.deinit();
        try owner.sync(f.client(), .{ .now = 100 }, &f.keys);
    }
    // A home that cannot be written, as for HOME=/nonexistent.
    const ctx = &f.env.ctx;
    const locked = try std.fs.path.join(ctx.allocator, &.{ f.env.path, "locked-home" });
    defer ctx.allocator.free(locked);
    try path.ensureDirExists(locked);
    var locked_dir = try path.openExistingDir(locked);
    defer locked_dir.close(path.currentIo());
    try locked_dir.setPermissions(path.currentIo(), .fromMode(0o555));
    defer locked_dir.setPermissions(path.currentIo(), .fromMode(0o755)) catch {};

    var cache = try f.userCache(true);
    defer cache.deinit();
    ctx.allocator.free(cache.user_dir.?);
    cache.user_dir = try std.fs.path.join(ctx.allocator, &.{ locked, ".cache", "mere", "repos", "x" });
    try cache.sync(f.client(), .{ .now = 5000, .interval_seconds = 900 }, &f.keys);
    try std.testing.expectEqualStrings(cache.shared_dir, cache.cache_dir);
    try cache.ensureRepository(&f.keys);

    // Strict sync still reports the failure.
    var strict = try f.userCache(true);
    defer strict.deinit();
    ctx.allocator.free(strict.user_dir.?);
    strict.user_dir = try std.fs.path.join(ctx.allocator, &.{ locked, ".cache", "mere", "repos", "x" });
    try std.testing.expectError(RepoCacheError.PermissionDenied, strict.sync(f.client(), .{ .now = 5000, .force = true, .allow_stale_fallback = false }, &f.keys));
}

test "without a sync a user with no usable copy does not read an untrusted shared one" {
    var f: UserCacheFixture = undefined;
    try f.init();
    defer f.deinit();
    try f.serve();
    {
        var owner = try f.ownerCache();
        defer owner.deinit();
        try owner.sync(f.client(), .{ .now = 100 }, &f.keys);
    }
    var cache = try f.userCache(false);
    defer cache.deinit();
    if (cache.ensureRepository(&f.keys)) |_| return error.TestUnexpectedResult else |_| {}
    try std.testing.expectEqualStrings(cache.user_dir.?, cache.cache_dir);
}

test "after a strict sync a user does not turn to the shared copy" {
    var f: UserCacheFixture = undefined;
    try f.init();
    defer f.deinit();
    try f.serve();
    {
        var owner = try f.ownerCache();
        defer owner.deinit();
        try owner.sync(f.client(), .{ .now = 100 }, &f.keys);
    }
    var cache = try f.userCache(true);
    defer cache.deinit();
    try cache.sync(f.client(), .{ .now = 200, .force = true, .allow_stale_fallback = false }, &f.keys);
    try std.testing.expectEqualStrings(cache.user_dir.?, cache.cache_dir);
    // The refreshed copy goes bad before it is opened.
    var dir = try path.openExistingDir(cache.user_dir.?);
    defer dir.close(path.currentIo());
    try dir.deleteFile(path.currentIo(), "current");
    _ = try publish.replaceFile(cache.ctx, dir, repo_history.REPO_DB_FILENAME, "not a database", .{});
    _ = try publish.replaceFile(cache.ctx, dir, repo_history.REPO_SIG_FILENAME, "not a signature", .{});
    if (cache.ensureRepository(&f.keys)) |_| return error.TestUnexpectedResult else |_| {}
    try std.testing.expectEqualStrings(cache.user_dir.?, cache.cache_dir);
}

test "ensurePackageArchiveCached uses dummy HTTP client" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }
    const ctx = &test_env.ctx;

    // ensurePackageArchiveCached now verifies the download against
    // pkg.archive_hash, so the dummy body's hash must be real - a
    // placeholder like "b" * 64 would (correctly) get rejected as a
    // hash mismatch.
    const archive_body = "archive-bytes";
    const archive_hash = try hash.calculateBytesHash(ctx.allocator, archive_body);
    defer ctx.allocator.free(archive_hash);

    var dummy = th.DummyClient.init(ctx.allocator);
    defer dummy.deinit();
    const archive_url = try ctx.allocator.print(
        "https://repo.example.com/packages/mypkg-1.2.3-1-x86_64-{s}.pkg.tar.zst",
        .{archive_hash},
    );
    defer ctx.allocator.free(archive_url);
    try dummy.set(archive_url, archive_body);
    var vtable = download.TransferClient.VTable{ .download_file = th.dummy_download_file };
    const client = download.TransferClient{ .ptr = @ptrCast(&dummy), .vtable = &vtable };

    var cache = try RepoCache.init(
        ctx,
        "testrepo",
        "https://repo.example.com",
        &.{},
        100,
    );
    defer cache.deinit();
    var pkg = Package{
        .ctx = ctx,
        .name = "mypkg",
        .version = "1.2.3",
        .release = 1,
        .arch = "x86_64",
        .signature = null,
        .dependencies = undefined,
        .provisions = undefined,
        .content_hash = archive_hash,
        .archive_hash = archive_hash,
    };

    const archive_path = try cache.ensurePackageArchiveCached(&pkg, client);
    defer ctx.allocator.free(archive_path);

    const file = try std.Io.Dir.openFileAbsolute(path.currentIo(), archive_path, .{});
    defer file.close(path.currentIo());
    var buf: [32]u8 = undefined;
    const n = try file.readPositionalAll(path.currentIo(), &buf, 0);
    try std.testing.expectEqualStrings("archive-bytes", buf[0..n]);
}

// Regression: ensurePackageArchiveCached previously downloaded archives
// with DownloadOptions{} (no expected_hash), so a tampered or corrupted
// archive would be silently cached and later extracted despite the repo
// db already knowing the correct archive_hash. It must now be rejected
// before ever landing in the cache.
test "ensurePackageArchiveCached rejects a downloaded archive that doesn't match the known hash" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }
    const ctx = &test_env.ctx;

    const correct_hash = try hash.calculateBytesHash(ctx.allocator, "expected-bytes");
    defer ctx.allocator.free(correct_hash);

    var dummy = th.DummyClient.init(ctx.allocator);
    defer dummy.deinit();
    const archive_url = try ctx.allocator.print(
        "https://repo.example.com/packages/mypkg-1.2.3-1-x86_64-{s}.pkg.tar.zst",
        .{correct_hash},
    );
    defer ctx.allocator.free(archive_url);
    // The server serves different bytes than what the (correct) hash promises -
    // a tampered mirror or a corrupted transfer, either way it must be rejected.
    try dummy.set(archive_url, "tampered-bytes-served-instead");
    var vtable = download.TransferClient.VTable{ .download_file = th.dummy_download_file };
    const client = download.TransferClient{ .ptr = @ptrCast(&dummy), .vtable = &vtable };

    var cache = try RepoCache.init(ctx, "testrepo", "https://repo.example.com", &.{}, 100);
    defer cache.deinit();
    var pkg = Package{
        .ctx = ctx,
        .name = "mypkg",
        .version = "1.2.3",
        .release = 1,
        .arch = "x86_64",
        .signature = null,
        .dependencies = undefined,
        .provisions = undefined,
        .content_hash = correct_hash,
        .archive_hash = correct_hash,
    };

    try std.testing.expectError(error.SignatureVerificationFailed, cache.ensurePackageArchiveCached(&pkg, client));

    // The bad archive must not have been left behind under its final name.
    const cache_path = try cache.archiveCachePath(&pkg);
    defer ctx.allocator.free(cache_path);
    std.Io.Dir.accessAbsolute(path.currentIo(), cache_path, .{}) catch |err| {
        try std.testing.expectEqual(error.FileNotFound, err);
        return;
    };
    return error.TestUnexpectedResult;
}

test "a refresh that falls back to cached metadata says why it failed" {
    var f: UserCacheFixture = undefined;
    try f.init();
    defer f.deinit();
    try f.serve();
    var cache = try f.ownerCache();
    defer cache.deinit();
    try cache.sync(f.client(), .{ .now = 100 }, &f.keys);

    const ctx = &f.env.ctx;
    var probe: UserCacheFixture.th.LogProbe = .{ .needle = "sync failed for repo shared: " ++ UserCacheFixture.db_url ++ ": HTTP 404; using verified cached metadata" };
    ctx.setEmitter(&probe.emitter);
    f.vtable = .{ .download_file = UserCacheFixture.th.failing_download_file };
    try cache.sync(f.client(), .{ .now = 5000, .interval_seconds = 900 }, &f.keys);
    try std.testing.expectEqual(@as(usize, 1), probe.seen);
    // The refresh succeeded with what it had: nothing is left to explain.
    try std.testing.expect(ctx.diagnostic_context == null);
}

test "looking for a cached copy does not replace why the refresh failed" {
    var f: UserCacheFixture = undefined;
    try f.init();
    defer f.deinit();
    try f.serve();
    var cache = try f.userCache(false);
    defer cache.deinit();
    try cache.sync(f.client(), .{ .now = 100, .force = true }, &f.keys);

    // The user's own copy no longer has a snapshot to read.
    const io = path.currentIo();
    var dir = try path.openExistingDir(cache.cache_dir);
    defer dir.close(io);
    try dir.deleteFile(io, "current");
    try dir.symLink(io, "snapshots/gone", "current", .{});

    const ctx = &f.env.ctx;
    f.vtable = .{ .download_file = UserCacheFixture.th.failing_download_file };
    try std.testing.expectError(error.Network, cache.sync(f.client(), .{ .now = 5000, .force = true }, &f.keys));
    try errors.expectExplained(ctx, error.Network, .{ .subject = UserCacheFixture.db_url, .details = "HTTP 404" });
}

test "a record of the last sync that cannot be read is named" {
    if (std.os.linux.geteuid() == 0) return error.SkipZigTest;
    var f: UserCacheFixture = undefined;
    try f.init();
    defer f.deinit();
    try f.serve();
    var cache = try f.ownerCache();
    defer cache.deinit();
    try cache.sync(f.client(), .{ .now = 100 }, &f.keys);

    const io = path.currentIo();
    var dir = try path.openExistingDir(cache.cache_dir);
    defer dir.close(io);
    try dir.deleteFile(io, last_sync_filename);
    const unreadable = try dir.createFile(io, last_sync_filename, .{ .permissions = std.Io.File.Permissions.fromMode(0) });
    unreadable.close(io);

    try std.testing.expectError(error.PermissionDenied, cache.sync(f.client(), .{ .now = 200 }, &f.keys));
    try errors.expectExplained(&f.env.ctx, error.PermissionDenied, .{ .subject = last_sync_filename, .details = "AccessDenied" });
}

test "cached files that cannot be read are named" {
    if (std.os.linux.geteuid() == 0) return error.SkipZigTest;
    var f: UserCacheFixture = undefined;
    try f.init();
    defer f.deinit();
    try f.serve();
    var cache = try f.ownerCache();
    defer cache.deinit();
    try cache.sync(f.client(), .{ .now = 100 }, &f.keys);
    {
        var paths = try buildRepoPaths(&cache, f.env.ctx.allocator);
        defer paths.deinit();
        const io = path.currentIo();
        const database = try std.Io.Dir.openFileAbsolute(io, paths.db_path, .{});
        defer database.close(io);
        try database.setPermissions(io, .fromMode(0));
    }

    try std.testing.expectError(error.PermissionDenied, cache.sync(f.client(), .{ .now = 200 }, &f.keys));
    try errors.expectExplained(&f.env.ctx, error.PermissionDenied, .{ .subject = repo_history.REPO_DB_FILENAME, .details = "AccessDenied" });
}

test "running out of memory while checking a signature is not a bad signature" {
    var f: UserCacheFixture = undefined;
    try f.init();
    defer f.deinit();
    var cache = try f.ownerCache();
    defer cache.deinit();
    try std.testing.expectEqual(error.OutOfMemory, cache.verificationFailure(error.OutOfMemory));
    try std.testing.expectEqual(error.SignatureInvalid, cache.verificationFailure(error.FileSystem));
}
