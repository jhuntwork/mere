const std = @import("std");
const repeat = @import("repeat.zig").repeat;
const mere = @import("mere.zig");
const split_staging = @import("build_orchestrator/split_staging.zig");
const packaging = @import("packaging.zig");
const path_mod = @import("path.zig");
const publish = @import("publish.zig");
const recipe = @import("recipe.zig");
const hash = @import("hash.zig");
const test_helpers = @import("test_helpers.zig");

pub const ArtifactKind = enum {
    source_fetch,
    source_unpack,
    profile_realize,
    phase_run,
    split_stage,
    package_archive,

    pub fn asString(self: ArtifactKind) []const u8 {
        return @tagName(self);
    }
};

pub const CacheError = error{
    OutOfMemory,
    FileSystem,
    PermissionDenied,
    MissingSigningKey,
    InvalidInput,
};

pub const CacheRecord = struct {
    kind: ArtifactKind,
    key_hex: []const u8,
    artifact_digest_hex: []const u8,
    actual_subpath: ?[]const u8,
    allocator: std.mem.Allocator,

    pub fn deinit(self: *CacheRecord) void {
        self.allocator.free(self.key_hex);
        self.allocator.free(self.artifact_digest_hex);
        if (self.actual_subpath) |subpath| self.allocator.free(subpath);
    }
};

pub const RestoredArtifact = struct {
    record: CacheRecord,
    restored_root: []const u8,
    actual_path: ?[]const u8,

    pub fn deinit(self: *RestoredArtifact) void {
        self.record.deinit();
        self.record.allocator.free(self.restored_root);
        if (self.actual_path) |path| self.record.allocator.free(path);
    }
};

pub const RestoredPackageArchive = struct {
    record: CacheRecord,
    archive_path: []const u8,
    content_hash: []const u8,
    archive_hash: []const u8,
    signature: []u8,

    pub fn deinit(self: *RestoredPackageArchive) void {
        self.record.deinit();
        self.record.allocator.free(self.archive_path);
        self.record.allocator.free(self.content_hash);
        self.record.allocator.free(self.archive_hash);
        self.record.allocator.free(self.signature);
    }
};

pub const CacheInspection = struct {
    record: CacheRecord,
    key_path: []const u8,
    artifact_dir: []const u8,
    artifact_meta_path: ?[]const u8,
    payload_dir: ?[]const u8,
    staging_dir: ?[]const u8,
    archive_path: ?[]const u8,
    sidecar_meta_path: ?[]const u8,
    allocator: std.mem.Allocator,

    pub fn deinit(self: *CacheInspection) void {
        self.record.deinit();
        self.allocator.free(self.key_path);
        self.allocator.free(self.artifact_dir);
        if (self.artifact_meta_path) |path| self.allocator.free(path);
        if (self.payload_dir) |path| self.allocator.free(path);
        if (self.staging_dir) |path| self.allocator.free(path);
        if (self.archive_path) |path| self.allocator.free(path);
        if (self.sidecar_meta_path) |path| self.allocator.free(path);
    }
};

pub const GcResult = struct {
    removed_key_records: usize = 0,
    removed_artifacts: usize = 0,
    retained_artifacts: usize = 0,
};

pub fn clear(
    allocator: std.mem.Allocator,
    ctx: *mere.Context,
) CacheError!usize {
    const cache_root = try buildCacheRoot(allocator, ctx);
    defer allocator.free(cache_root);

    ctx.acquireBuildCacheLock(cache_root) catch |err| {
        return ctx.failFmt(mapFsError(err), cache_root, "failed to acquire build cache lock ({s})", .{@errorName(err)});
    };
    defer ctx.releaseBuildCacheLock();

    const io = path_mod.currentIo();

    var dir = path_mod.openExistingDir(cache_root) catch |err| {
        return switch (err) {
            error.FileNotFound => 0,
            else => mapFsError(err),
        };
    };
    defer dir.close(io);

    var iter = dir.iterate();
    var removed_count: usize = 0;

    while (iter.next(io) catch |err| return mapFsError(err)) |entry| {
        // Skip the lock file itself - it's cache infrastructure (created by
        // acquireBuildCacheLock above, currently held open), not cache content.
        if (std.mem.eql(u8, entry.name, ".lock")) continue;

        switch (entry.kind) {
            .directory => dir.deleteTree(io, entry.name) catch |err| return mapFsError(err),
            else => dir.deleteFile(io, entry.name) catch |err| return mapFsError(err),
        }

        removed_count += 1;
    }

    return removed_count;
}

pub fn parseArtifactKind(name: []const u8) ?ArtifactKind {
    return std.meta.stringToEnum(ArtifactKind, name);
}

pub fn computeSourceFetchKey(
    allocator: std.mem.Allocator,
    ctx: *mere.Context,
    recipe_dir: []const u8,
    parsed_recipe: *const recipe.Recipe,
) CacheError![]const u8 {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(allocator);
    var out_buf: std.Io.Writer.Allocating = .fromArrayList(allocator, &buf);
    const out = &out_buf.writer;

    out.writeAll("source-fetch-v1\n") catch return error.OutOfMemory;
    try appendRecipeVars(out, parsed_recipe);
    try appendSourceInputs(allocator, ctx, out, recipe_dir, parsed_recipe);
    try appendRecipeCompanionInputs(ctx, out, recipe_dir);

    buf = out_buf.toArrayList();
    return hash.calculateBytesHash(allocator, buf.items) catch |err| mapHashError(err);
}

pub fn computeSourceUnpackKey(
    allocator: std.mem.Allocator,
    fetch_key_hex: []const u8,
) CacheError![]const u8 {
    return allocator.print("source-unpack-v2-{s}", .{fetch_key_hex}) catch error.OutOfMemory;
}

/// A dependency's resolved identity, as it will actually be installed —
/// not just the name a recipe's `depends` list asks for. Callers resolve
/// once and pass the result here so the cache key reflects what would
/// actually get installed right now.
pub const ResolvedDependency = struct {
    name: []const u8,
    content_hash: []const u8,
};

pub fn computeProfileRealizeKey(
    allocator: std.mem.Allocator,
    ctx: *mere.Context,
    parsed_recipe: *const recipe.Recipe,
    config: *const @import("config.zig").Config,
    resolved_deps: []const ResolvedDependency,
) CacheError![]const u8 {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(allocator);
    var out_buf: std.Io.Writer.Allocating = .fromArrayList(allocator, &buf);
    const out = &out_buf.writer;

    out.writeAll("profile-realize-v2\n") catch return error.OutOfMemory;
    out.print("root={s}\n", .{ctx.root()}) catch return error.OutOfMemory;
    out.print("arch={s}\n", .{parsed_recipe.arch orelse ""}) catch return error.OutOfMemory;
    // Resolved package identities (name + content hash), not just the
    // recipe's raw dependency names: a repo sync that bumps a dependency
    // to a new version must invalidate this key even though the recipe
    // itself is unchanged. Sorted by name here so the key is stable
    // regardless of what order the resolver produced them in.
    const sorted_deps = allocator.dupe(ResolvedDependency, resolved_deps) catch return error.OutOfMemory;
    defer allocator.free(sorted_deps);
    std.sort.pdq(ResolvedDependency, sorted_deps, {}, struct {
        fn lessThan(_: void, a: ResolvedDependency, b: ResolvedDependency) bool {
            return std.mem.lessThan(u8, a.name, b.name);
        }
    }.lessThan);
    for (sorted_deps) |dep| {
        out.print("dep={s}@{s}\n", .{ dep.name, dep.content_hash }) catch return error.OutOfMemory;
    }

    const config_kdl = config.toKdl() catch |err| {
        return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
        };
    };
    defer config.alloc.free(config_kdl);
    out.writeAll(config_kdl) catch return error.OutOfMemory;

    buf = out_buf.toArrayList();
    return hash.calculateBytesHash(allocator, buf.items) catch |err| {
        return mapHashError(err);
    };
}

test "computeProfileRealizeKey changes when a resolved dependency's content hash changes" {
    const config_mod = @import("config.zig");
    var test_env = try test_helpers.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }
    const ctx = &test_env.ctx;

    const recipe_buf =
        \\recipe {
        \\  name "demo"
        \\  version "1.0.0"
        \\  release 1
        \\  depends "openssl"
        \\}
        \\source "source.txt" {}
        \\package "demo" {
        \\  files "usr/share/demo/*"
        \\}
    ;
    var parsed_recipe = try recipe.parse(ctx, recipe_buf);
    defer parsed_recipe.deinit();

    var config = config_mod.Config.init(ctx, ctx.allocator);
    defer config.deinit();

    const deps_v1 = [_]ResolvedDependency{.{ .name = "openssl", .content_hash = repeat("a", 64) }};
    const deps_v2 = [_]ResolvedDependency{.{ .name = "openssl", .content_hash = repeat("b", 64) }};

    // A repo sync that bumps openssl to a new build (new content hash, same
    // recipe, same config) must change the key — otherwise a stale cached
    // profile tree gets served forever.
    const key_v1 = try computeProfileRealizeKey(ctx.allocator, ctx, &parsed_recipe, &config, &deps_v1);
    defer ctx.allocator.free(key_v1);
    const key_v2 = try computeProfileRealizeKey(ctx.allocator, ctx, &parsed_recipe, &config, &deps_v2);
    defer ctx.allocator.free(key_v2);
    try std.testing.expect(!std.mem.eql(u8, key_v1, key_v2));

    // Same resolved deps must still produce the same key (idempotence).
    const key_v1_again = try computeProfileRealizeKey(ctx.allocator, ctx, &parsed_recipe, &config, &deps_v1);
    defer ctx.allocator.free(key_v1_again);
    try std.testing.expectEqualStrings(key_v1, key_v1_again);
}

pub fn computePhaseStepKey(
    allocator: std.mem.Allocator,
    phase_name: []const u8,
    script: []const u8,
    recipe_env: []const recipe.KV,
    phase_env: []const recipe.KV,
    source_tree_hash: []const u8,
    profile_tree_hash: []const u8,
    ns_working_dir: []const u8,
    network_denied: bool,
) CacheError![]const u8 {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(allocator);
    var out_buf: std.Io.Writer.Allocating = .fromArrayList(allocator, &buf);
    const out = &out_buf.writer;

    // A result produced with network access must not be replayed for a run that
    // denies it: the restored phase would hide a download the run cannot make.
    out.writeAll("phase-step-v2\n") catch return error.OutOfMemory;
    out.print("phase={s}\n", .{phase_name}) catch return error.OutOfMemory;
    out.print("script={s}\n", .{script}) catch return error.OutOfMemory;
    out.print("source_tree={s}\n", .{source_tree_hash}) catch return error.OutOfMemory;
    out.print("profile_tree={s}\n", .{profile_tree_hash}) catch return error.OutOfMemory;
    out.print("working_dir={s}\n", .{ns_working_dir}) catch return error.OutOfMemory;
    out.print("network={s}\n", .{if (network_denied) "deny" else "allow"}) catch return error.OutOfMemory;
    try appendKvList(out, "recipe_env", recipe_env);
    try appendKvList(out, "phase_env", phase_env);

    buf = out_buf.toArrayList();
    return hash.calculateBytesHash(allocator, buf.items) catch |err| {
        return mapHashError(err);
    };
}

pub fn computeSplitStageKey(
    allocator: std.mem.Allocator,
    parsed_recipe: *const recipe.Recipe,
    destdir_tree_hash: []const u8,
) CacheError![]const u8 {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(allocator);
    var out_buf: std.Io.Writer.Allocating = .fromArrayList(allocator, &buf);
    const out = &out_buf.writer;

    out.writeAll("split-stage-v1\n") catch return error.OutOfMemory;
    out.print("destdir={s}\n", .{destdir_tree_hash}) catch return error.OutOfMemory;
    for (parsed_recipe.packages.items, 0..) |pkg, idx| {
        out.print("package[{d}].name={s}\n", .{ idx, pkg.name }) catch return error.OutOfMemory;
        for (pkg.pkgfiles.items) |pattern| {
            out.print("package[{d}].pattern={s}\n", .{ idx, pattern }) catch return error.OutOfMemory;
        }
    }

    buf = out_buf.toArrayList();
    return hash.calculateBytesHash(allocator, buf.items) catch |err| {
        return mapHashError(err);
    };
}

pub fn computePackageArchiveKey(
    allocator: std.mem.Allocator,
    ctx: *mere.Context,
    parsed_recipe: *const recipe.Recipe,
    artifact: *const recipe.BuildArtifact,
    staging_tree_hash: []const u8,
    injected_dependencies: []const packaging.InjectedDependency,
) CacheError![]const u8 {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(allocator);
    var out_buf: std.Io.Writer.Allocating = .fromArrayList(allocator, &buf);
    errdefer buf = out_buf.toArrayList();
    const out = &out_buf.writer;

    out.writeAll("package-archive-v1\n") catch return error.OutOfMemory;
    out.print("staging={s}\n", .{staging_tree_hash}) catch return error.OutOfMemory;
    out.print("name={s}\n", .{if (artifact.name.len > 0) artifact.name else parsed_recipe.name}) catch return error.OutOfMemory;
    out.print("version={s}\n", .{parsed_recipe.version}) catch return error.OutOfMemory;
    out.print("release={d}\n", .{parsed_recipe.release}) catch return error.OutOfMemory;
    out.print("arch={s}\n", .{parsed_recipe.arch orelse "any"}) catch return error.OutOfMemory;

    for (artifact.services.items, 0..) |service, index| {
        out.print("service[{d}].name={s}\n", .{ index, service.name }) catch return error.OutOfMemory;
        out.print("service[{d}].type={s}\n", .{ index, @tagName(service.service_type) }) catch return error.OutOfMemory;
        out.print("service[{d}].essential={}\n", .{ index, service.essential }) catch return error.OutOfMemory;
        out.print("service[{d}].log={}\n", .{ index, service.log }) catch return error.OutOfMemory;
        out.print("service[{d}].ready-notification={d}\n", .{ index, service.ready_notification orelse -1 }) catch return error.OutOfMemory;
        for (service.command.items) |value| out.print("service[{d}].command={s}\n", .{ index, value }) catch return error.OutOfMemory;
        for (service.up.items) |value| out.print("service[{d}].up={s}\n", .{ index, value }) catch return error.OutOfMemory;
        for (service.down.items) |value| out.print("service[{d}].down={s}\n", .{ index, value }) catch return error.OutOfMemory;
        for (service.depends_on.items) |value| out.print("service[{d}].depends-on={s}\n", .{ index, value }) catch return error.OutOfMemory;
    }

    const signing_key_hash = try computeSigningKeyHash(ctx);
    defer ctx.allocator.free(signing_key_hash);
    out.print("signing_key={s}\n", .{signing_key_hash}) catch return error.OutOfMemory;

    for (injected_dependencies) |dep| {
        out.print("dep.{s}={s}\n", .{ dep.dep_type.toNodeName(), dep.value }) catch return error.OutOfMemory;
        out.print("dep-constraint={s}\n", .{dep.version_constraint orelse ""}) catch return error.OutOfMemory;
    }

    buf = out_buf.toArrayList();
    return hash.calculateBytesHash(allocator, buf.items) catch |err| {
        return mapHashError(err);
    };
}

pub fn storeDirectoryForKey(
    allocator: std.mem.Allocator,
    ctx: *mere.Context,
    kind: ArtifactKind,
    key_hex: []const u8,
    src_dir: []const u8,
    actual_path: ?[]const u8,
) CacheError!CacheRecord {
    const cache_root = buildCacheRoot(allocator, ctx) catch |err| {
        return ctx.failFmt(err, src_dir, "failed to resolve build cache root ({s})", .{@errorName(err)});
    };
    defer allocator.free(cache_root);

    ctx.acquireBuildCacheLock(cache_root) catch |err| {
        return ctx.failFmt(mapFsError(err), cache_root, "failed to acquire build cache lock ({s})", .{@errorName(err)});
    };
    defer ctx.releaseBuildCacheLock();

    const artifacts_root = std.fs.path.join(allocator, &.{ cache_root, "artifacts" }) catch |err| {
        return ctx.failFmt(mapFsError(err), cache_root, "failed to build cache artifacts path ({s})", .{@errorName(err)});
    };
    defer allocator.free(artifacts_root);
    const keys_root = std.fs.path.join(allocator, &.{ cache_root, "keys", kind.asString() }) catch |err| {
        return ctx.failFmt(mapFsError(err), cache_root, "failed to build cache keys path for {s} ({s})", .{ kind.asString(), @errorName(err) });
    };
    defer allocator.free(keys_root);
    try ensurePath(ctx, artifacts_root);
    try ensurePath(ctx, keys_root);

    const artifact_digest_hex = hash.calculateBuildSnapshotHash(allocator, src_dir, null) catch |err| {
        return ctx.failFmt(mapHashError(err), src_dir, "failed to hash source tree for cache storage ({s})", .{@errorName(err)});
    };
    errdefer allocator.free(artifact_digest_hex);

    const artifact_dir = std.fs.path.join(allocator, &.{ artifacts_root, artifact_digest_hex }) catch |err| {
        return ctx.failFmt(mapFsError(err), artifacts_root, "failed to build artifact cache dir for {s} ({s})", .{ artifact_digest_hex, @errorName(err) });
    };
    defer allocator.free(artifact_dir);
    const payload_dir = std.fs.path.join(allocator, &.{ artifact_dir, "payload" }) catch |err| {
        return ctx.failFmt(mapFsError(err), artifact_dir, "failed to build cache payload dir ({s})", .{@errorName(err)});
    };
    defer allocator.free(payload_dir);
    const metadata_path = std.fs.path.join(allocator, &.{ artifact_dir, "meta.kdl" }) catch |err| {
        return ctx.failFmt(mapFsError(err), artifact_dir, "failed to build cache metadata path ({s})", .{@errorName(err)});
    };
    defer allocator.free(metadata_path);

    const payload_exists = try isStored(ctx, payload_dir);
    if (!payload_exists) {
        try ensurePath(ctx, artifact_dir);
        copyTreeAtomic(allocator, ctx, src_dir, payload_dir) catch |err| {
            if (ctx.getDiagnosticContext().details == null) {
                ctx.setDiagnosticContextFmt(payload_dir, "failed to copy source tree into cache payload ({s})", .{@errorName(err)});
            }
            return err;
        };
        writeArtifactMetadata(ctx, metadata_path, kind, artifact_digest_hex) catch |err| {
            return ctx.failFmt(err, metadata_path, "failed to write cache artifact metadata ({s})", .{@errorName(err)});
        };
    }

    const actual_subpath = computeActualSubpath(allocator, src_dir, actual_path) catch |err| {
        return ctx.failFmt(err, src_dir, "failed to compute cached actual subpath ({s})", .{@errorName(err)});
    };
    errdefer if (actual_subpath) |subpath| allocator.free(subpath);

    const key_path = std.fs.path.join(allocator, &.{ keys_root, keyHexFilename(key_hex) }) catch |err| {
        return ctx.failFmt(mapFsError(err), keys_root, "failed to build cache key record path for {s} ({s})", .{ key_hex, @errorName(err) });
    };
    defer allocator.free(key_path);
    writeKeyRecord(ctx, allocator, key_path, kind, key_hex, artifact_digest_hex, actual_subpath) catch |err| {
        return ctx.failFmt(err, key_path, "failed to write cache key record ({s})", .{@errorName(err)});
    };

    return CacheRecord{
        .kind = kind,
        .key_hex = try allocator.dupe(u8, key_hex),
        .artifact_digest_hex = artifact_digest_hex,
        .actual_subpath = actual_subpath,
        .allocator = allocator,
    };
}

pub fn restoreDirectoryForKey(
    allocator: std.mem.Allocator,
    ctx: *mere.Context,
    kind: ArtifactKind,
    key_hex: []const u8,
    dest_dir: []const u8,
) CacheError!?RestoredArtifact {
    const cache_root = try buildCacheRoot(allocator, ctx);
    defer allocator.free(cache_root);

    const keys_root = std.fs.path.join(allocator, &.{ cache_root, "keys", kind.asString() }) catch |err| {
        return ctx.failFmt(err, cache_root, "failed to build cache keys path ({s})", .{@errorName(err)});
    };
    defer allocator.free(keys_root);
    const key_path = std.fs.path.join(allocator, &.{ keys_root, keyHexFilename(key_hex) }) catch |err| {
        return ctx.failFmt(err, keys_root, "failed to build cache key path for {s} ({s})", .{ key_hex, @errorName(err) });
    };
    defer allocator.free(key_path);

    var record = (try usableKeyRecord(allocator, ctx, kind, key_hex, key_path)) orelse return null;
    errdefer record.deinit();

    const payload_dir = std.fs.path.join(allocator, &.{ cache_root, "artifacts", record.artifact_digest_hex, "payload" }) catch |err| {
        return ctx.failFmt(err, cache_root, "failed to build cache payload path for artifact {s} ({s})", .{ record.artifact_digest_hex, @errorName(err) });
    };
    defer allocator.free(payload_dir);
    if (!try isStored(ctx, payload_dir)) {
        record.deinit();
        return null;
    }

    replaceTreeFromCache(allocator, ctx, payload_dir, dest_dir) catch |err| {
        return ctx.addContext(err, "restoring the cached {s} tree to {s}", .{ kind.asString(), dest_dir });
    };

    const restored_root = allocator.dupe(u8, dest_dir) catch |err| {
        return ctx.failFmt(err, dest_dir, "failed to copy restored cache root ({s})", .{@errorName(err)});
    };
    errdefer allocator.free(restored_root);

    const actual_path = if (record.actual_subpath) |subpath|
        std.fs.path.join(allocator, &.{ dest_dir, subpath }) catch |err| {
            return ctx.failFmt(err, dest_dir, "failed to build restored cache subpath '{s}' ({s})", .{ subpath, @errorName(err) });
        }
    else
        null;
    errdefer if (actual_path) |path| allocator.free(path);

    return RestoredArtifact{
        .record = record,
        .restored_root = restored_root,
        .actual_path = actual_path,
    };
}

pub fn invalidateKey(
    allocator: std.mem.Allocator,
    ctx: *mere.Context,
    kind: ArtifactKind,
    key_hex: []const u8,
) CacheError!bool {
    const cache_root = try buildCacheRoot(allocator, ctx);
    defer allocator.free(cache_root);

    ctx.acquireBuildCacheLock(cache_root) catch |err| {
        return ctx.failFmt(mapFsError(err), cache_root, "failed to acquire build cache lock ({s})", .{@errorName(err)});
    };
    defer ctx.releaseBuildCacheLock();

    const keys_root = std.fs.path.join(allocator, &.{ cache_root, "keys", kind.asString() }) catch |err| {
        return ctx.failFmt(mapFsError(err), cache_root, "failed to build cache keys path for {s} ({s})", .{ kind.asString(), @errorName(err) });
    };
    defer allocator.free(keys_root);

    const key_path = std.fs.path.join(allocator, &.{ keys_root, keyHexFilename(key_hex) }) catch |err| {
        return ctx.failFmt(mapFsError(err), keys_root, "failed to build cache key path for {s} ({s})", .{ key_hex, @errorName(err) });
    };
    defer allocator.free(key_path);

    std.Io.Dir.deleteFileAbsolute(path_mod.currentIo(), key_path) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => {
            return ctx.failFmt(mapFsError(err), key_path, "failed to invalidate cache key record ({s})", .{@errorName(err)});
        },
    };

    return true;
}

pub fn inspectKey(
    allocator: std.mem.Allocator,
    ctx: *mere.Context,
    kind: ArtifactKind,
    key_hex: []const u8,
) CacheError!?CacheInspection {
    const cache_root = try buildCacheRoot(allocator, ctx);
    defer allocator.free(cache_root);

    const keys_root = try std.fs.path.join(allocator, &.{ cache_root, "keys", kind.asString() });
    defer allocator.free(keys_root);
    const key_path = try std.fs.path.join(allocator, &.{ keys_root, keyHexFilename(key_hex) });
    defer allocator.free(key_path);
    if (!fileExists(key_path)) return null;

    var record = try readKeyRecord(allocator, kind, key_path);
    errdefer record.deinit();

    const artifact_dir = try std.fs.path.join(allocator, &.{ cache_root, "artifacts", record.artifact_digest_hex });
    errdefer allocator.free(artifact_dir);

    const artifact_meta_path = blk: {
        const path = try std.fs.path.join(allocator, &.{ artifact_dir, "meta.kdl" });
        if (!fileExists(path)) {
            allocator.free(path);
            break :blk null;
        }
        break :blk path;
    };
    errdefer if (artifact_meta_path) |path| allocator.free(path);

    const payload_dir = if (kind == .package_archive) null else blk: {
        const path = try std.fs.path.join(allocator, &.{ artifact_dir, "payload" });
        if (!dirExists(path)) {
            allocator.free(path);
            break :blk null;
        }
        break :blk path;
    };
    errdefer if (payload_dir) |path| allocator.free(path);

    const staging_dir = if (kind == .package_archive) blk: {
        const path = try std.fs.path.join(allocator, &.{ artifact_dir, "staging" });
        if (!dirExists(path)) {
            allocator.free(path);
            break :blk null;
        }
        break :blk path;
    } else null;
    errdefer if (staging_dir) |path| allocator.free(path);

    const archive_path = if (kind == .package_archive) blk: {
        const path = try std.fs.path.join(allocator, &.{ artifact_dir, "archive.pkg.tar.zst" });
        if (!fileExists(path)) {
            allocator.free(path);
            break :blk null;
        }
        break :blk path;
    } else null;
    errdefer if (archive_path) |path| allocator.free(path);

    const sidecar_meta_path = switch (kind) {
        .split_stage => blk: {
            const path = try std.fs.path.join(allocator, &.{ artifact_dir, "split-stage.kdl" });
            if (!fileExists(path)) {
                allocator.free(path);
                break :blk null;
            }
            break :blk path;
        },
        .package_archive => blk: {
            const path = try std.fs.path.join(allocator, &.{ artifact_dir, "package-archive.kdl" });
            if (!fileExists(path)) {
                allocator.free(path);
                break :blk null;
            }
            break :blk path;
        },
        else => null,
    };
    errdefer if (sidecar_meta_path) |path| allocator.free(path);

    return CacheInspection{
        .record = record,
        .key_path = try allocator.dupe(u8, key_path),
        .artifact_dir = artifact_dir,
        .artifact_meta_path = artifact_meta_path,
        .payload_dir = payload_dir,
        .staging_dir = staging_dir,
        .archive_path = archive_path,
        .sidecar_meta_path = sidecar_meta_path,
        .allocator = allocator,
    };
}

pub fn gc(
    allocator: std.mem.Allocator,
    ctx: *mere.Context,
) CacheError!GcResult {
    const cache_root = try buildCacheRoot(allocator, ctx);
    defer allocator.free(cache_root);
    if (!dirExists(cache_root)) return .{};

    ctx.acquireBuildCacheLock(cache_root) catch |err| {
        return ctx.failFmt(mapFsError(err), cache_root, "failed to acquire build cache lock ({s})", .{@errorName(err)});
    };
    defer ctx.releaseBuildCacheLock();

    const io = path_mod.currentIo();

    const keys_root = try std.fs.path.join(allocator, &.{ cache_root, "keys" });
    defer allocator.free(keys_root);
    const artifacts_root = try std.fs.path.join(allocator, &.{ cache_root, "artifacts" });
    defer allocator.free(artifacts_root);

    var result = GcResult{};
    var referenced_artifacts = std.StringHashMap(void).init(allocator);
    defer {
        var it = referenced_artifacts.keyIterator();
        while (it.next()) |key| allocator.free(key.*);
        referenced_artifacts.deinit();
    }

    const all_kinds = [_]ArtifactKind{
        .source_fetch,
        .source_unpack,
        .profile_realize,
        .phase_run,
        .split_stage,
        .package_archive,
    };

    for (all_kinds) |kind| {
        const kind_keys_dir = try std.fs.path.join(allocator, &.{ keys_root, kind.asString() });
        defer allocator.free(kind_keys_dir);
        if (!dirExists(kind_keys_dir)) continue;

        var dir = path_mod.openExistingDir(kind_keys_dir) catch |err| {
            return mapFsError(err);
        };
        defer dir.close(io);

        var walker = dir.walk(allocator) catch |err| {
            return mapFsError(err);
        };
        defer walker.deinit();

        while (walker.next(io) catch |err| return mapFsError(err)) |entry| {
            if (entry.kind != .file) continue;

            const key_path = try std.fs.path.join(allocator, &.{ kind_keys_dir, entry.path });
            defer allocator.free(key_path);

            var record = readKeyRecord(allocator, kind, key_path) catch |err| {
                if (fileExists(key_path)) {
                    std.Io.Dir.deleteFileAbsolute(io, key_path) catch |delete_err| return mapFsError(delete_err);
                    result.removed_key_records += 1;
                }
                switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => continue,
                }
            };
            defer record.deinit();

            const artifact_dir = try std.fs.path.join(allocator, &.{ artifacts_root, record.artifact_digest_hex });
            defer allocator.free(artifact_dir);
            if (!artifactPayloadExists(allocator, kind, artifact_dir)) {
                std.Io.Dir.deleteFileAbsolute(io, key_path) catch |err| return mapFsError(err);
                result.removed_key_records += 1;
                continue;
            }

            const digest_key = try allocator.dupe(u8, record.artifact_digest_hex);
            errdefer allocator.free(digest_key);
            referenced_artifacts.put(digest_key, {}) catch |err| {
                allocator.free(digest_key);
                return switch (err) {
                    error.OutOfMemory => error.OutOfMemory,
                };
            };
        }
    }

    if (!dirExists(artifacts_root)) return result;

    var artifacts_dir = path_mod.openExistingDir(artifacts_root) catch |err| {
        return mapFsError(err);
    };
    defer artifacts_dir.close(io);

    var artifact_iter = artifacts_dir.iterate();
    while (artifact_iter.next(io) catch |err| return mapFsError(err)) |entry| {
        if (entry.kind != .directory) continue;

        if (referenced_artifacts.contains(entry.name)) {
            result.retained_artifacts += 1;
            continue;
        }

        artifacts_dir.deleteTree(io, entry.name) catch |err| return mapFsError(err);
        result.removed_artifacts += 1;
    }

    return result;
}

fn buildCacheRoot(allocator: std.mem.Allocator, ctx: *mere.Context) CacheError![]const u8 {
    return std.fs.path.join(allocator, &.{ ctx.root(), "mere", "dev", "cache", "build" }) catch error.OutOfMemory;
}

fn artifactPayloadExists(allocator: std.mem.Allocator, kind: ArtifactKind, artifact_dir: []const u8) bool {
    return switch (kind) {
        .package_archive => blk: {
            const archive_path = std.fs.path.join(allocator, &.{ artifact_dir, "archive.pkg.tar.zst" }) catch return false;
            defer allocator.free(archive_path);
            break :blk fileExists(archive_path);
        },
        else => blk: {
            const payload_dir = std.fs.path.join(allocator, &.{ artifact_dir, "payload" }) catch return false;
            defer allocator.free(payload_dir);
            break :blk dirExists(payload_dir);
        },
    };
}

pub fn storeSplitStagingForKey(
    allocator: std.mem.Allocator,
    ctx: *mere.Context,
    key_hex: []const u8,
    workspace_recipe_root: []const u8,
    staged_packages: []const split_staging.StagedPackage,
) CacheError!CacheRecord {
    const pkg_root = try std.fs.path.join(allocator, &.{ workspace_recipe_root, "pkg" });
    defer allocator.free(pkg_root);

    const cache_root = try buildCacheRoot(allocator, ctx);
    defer allocator.free(cache_root);

    ctx.acquireBuildCacheLock(cache_root) catch |err| {
        return ctx.failFmt(mapFsError(err), cache_root, "failed to acquire build cache lock ({s})", .{@errorName(err)});
    };
    defer ctx.releaseBuildCacheLock();

    var record = try storeDirectoryForKey(allocator, ctx, .split_stage, key_hex, pkg_root, null);
    errdefer record.deinit();
    const metadata_path = try std.fs.path.join(allocator, &.{ cache_root, "artifacts", record.artifact_digest_hex, "split-stage.kdl" });
    defer allocator.free(metadata_path);
    try writeSplitStageMetadata(ctx, allocator, metadata_path, staged_packages);
    return record;
}

pub fn restoreSplitStagingForKey(
    allocator: std.mem.Allocator,
    ctx: *mere.Context,
    key_hex: []const u8,
    workspace_recipe_root: []const u8,
    packages: []const recipe.BuildArtifact,
    staged_packages: *std.ArrayList(split_staging.StagedPackage),
) CacheError!?CacheRecord {
    const pkg_root = std.fs.path.join(allocator, &.{ workspace_recipe_root, "pkg" }) catch |err| {
        return ctx.failFmt(err, workspace_recipe_root, "failed to build split-stage package root ({s})", .{@errorName(err)});
    };
    defer allocator.free(pkg_root);

    var restored = try restoreDirectoryForKey(allocator, ctx, .split_stage, key_hex, pkg_root);
    if (restored == null) return null;
    defer restored.?.deinit();

    split_staging.clearStagedPackages(allocator, staged_packages);

    const cache_root = try buildCacheRoot(allocator, ctx);
    defer allocator.free(cache_root);
    const metadata_path = std.fs.path.join(allocator, &.{ cache_root, "artifacts", restored.?.record.artifact_digest_hex, "split-stage.kdl" }) catch |err| {
        return ctx.failFmt(err, cache_root, "failed to build split-stage metadata path for artifact {s} ({s})", .{ restored.?.record.artifact_digest_hex, @errorName(err) });
    };
    defer allocator.free(metadata_path);
    const prior_record = ctx.diagnostic_context;
    readSplitStageMetadata(allocator, ctx, metadata_path, workspace_recipe_root, packages, staged_packages) catch |err| switch (err) {
        // The packages are staged again after a miss, which replaces both the
        // tree restored above and the damaged metadata.
        error.InvalidInput, error.FileSystem => {
            ctx.debug("ignoring cached split packages whose metadata is damaged: {s} ({s})", .{ metadata_path, ctx.reasonFor(err) });
            ctx.diagnostic_context = prior_record;
            split_staging.clearStagedPackages(allocator, staged_packages);
            return null;
        },
        else => return err,
    };

    const key_copy = try allocator.dupe(u8, restored.?.record.key_hex);
    errdefer allocator.free(key_copy);
    return CacheRecord{
        .kind = restored.?.record.kind,
        .key_hex = key_copy,
        .artifact_digest_hex = try allocator.dupe(u8, restored.?.record.artifact_digest_hex),
        .actual_subpath = null,
        .allocator = allocator,
    };
}

pub fn storePackageArchiveForKey(
    allocator: std.mem.Allocator,
    ctx: *mere.Context,
    key_hex: []const u8,
    staging_dir: []const u8,
    archive_path: []const u8,
    content_hash: []const u8,
    archive_hash: []const u8,
    signature: []const u8,
) CacheError!CacheRecord {
    const cache_root = try buildCacheRoot(allocator, ctx);
    defer allocator.free(cache_root);

    ctx.acquireBuildCacheLock(cache_root) catch |err| {
        return ctx.failFmt(mapFsError(err), cache_root, "failed to acquire build cache lock ({s})", .{@errorName(err)});
    };
    defer ctx.releaseBuildCacheLock();

    const artifacts_root = try std.fs.path.join(allocator, &.{ cache_root, "artifacts" });
    defer allocator.free(artifacts_root);
    const keys_root = try std.fs.path.join(allocator, &.{ cache_root, "keys", ArtifactKind.package_archive.asString() });
    defer allocator.free(keys_root);
    try ensurePath(ctx, artifacts_root);
    try ensurePath(ctx, keys_root);

    const artifact_digest_hex = hash.calculateFileHash(ctx, archive_path) catch |err| return ctx.remap(err, mapHashError(err));
    errdefer allocator.free(artifact_digest_hex);
    if (!std.mem.eql(u8, artifact_digest_hex, archive_hash)) {
        return error.InvalidInput;
    }

    const artifact_dir = try std.fs.path.join(allocator, &.{ artifacts_root, artifact_digest_hex });
    defer allocator.free(artifact_dir);
    const metadata_path = try std.fs.path.join(allocator, &.{ artifact_dir, "meta.kdl" });
    defer allocator.free(metadata_path);
    const staging_cache_dir = try std.fs.path.join(allocator, &.{ artifact_dir, "staging" });
    defer allocator.free(staging_cache_dir);
    const archive_cache_path = try std.fs.path.join(allocator, &.{ artifact_dir, "archive.pkg.tar.zst" });
    defer allocator.free(archive_cache_path);
    const package_meta_path = try std.fs.path.join(allocator, &.{ artifact_dir, "package-archive.kdl" });
    defer allocator.free(package_meta_path);

    // An interrupted build can leave any part missing or cut short, so each
    // is checked, and the small metadata is always written.
    try ensurePath(ctx, artifact_dir);
    try writeArtifactMetadata(ctx, metadata_path, .package_archive, artifact_digest_hex);
    if (!try isStored(ctx, staging_cache_dir)) try copyTreeAtomic(allocator, ctx, staging_dir, staging_cache_dir);
    if (!try fileHasHash(ctx, archive_cache_path, archive_hash)) try copyFileReplace(allocator, ctx, archive_path, archive_cache_path);
    try writePackageArchiveMetadata(ctx, allocator, package_meta_path, std.fs.path.basename(archive_path), content_hash, archive_hash, signature);

    const key_path = try std.fs.path.join(allocator, &.{ keys_root, keyHexFilename(key_hex) });
    defer allocator.free(key_path);
    try writeKeyRecord(ctx, allocator, key_path, .package_archive, key_hex, artifact_digest_hex, null);

    return CacheRecord{
        .kind = .package_archive,
        .key_hex = try allocator.dupe(u8, key_hex),
        .artifact_digest_hex = artifact_digest_hex,
        .actual_subpath = null,
        .allocator = allocator,
    };
}

pub fn restorePackageArchiveForKey(
    allocator: std.mem.Allocator,
    ctx: *mere.Context,
    key_hex: []const u8,
    staging_dir: []const u8,
    output_dir: []const u8,
) CacheError!?RestoredPackageArchive {
    const cache_root = try buildCacheRoot(allocator, ctx);
    defer allocator.free(cache_root);

    const keys_root = try std.fs.path.join(allocator, &.{ cache_root, "keys", ArtifactKind.package_archive.asString() });
    defer allocator.free(keys_root);
    const key_path = try std.fs.path.join(allocator, &.{ keys_root, keyHexFilename(key_hex) });
    defer allocator.free(key_path);
    var record = (try usableKeyRecord(allocator, ctx, .package_archive, key_hex, key_path)) orelse return null;
    var hit = false;
    defer if (!hit) record.deinit();

    const artifact_dir = try std.fs.path.join(allocator, &.{ cache_root, "artifacts", record.artifact_digest_hex });
    defer allocator.free(artifact_dir);
    const staging_cache_dir = try std.fs.path.join(allocator, &.{ artifact_dir, "staging" });
    defer allocator.free(staging_cache_dir);
    const archive_cache_path = try std.fs.path.join(allocator, &.{ artifact_dir, "archive.pkg.tar.zst" });
    defer allocator.free(archive_cache_path);
    const package_meta_path = try std.fs.path.join(allocator, &.{ artifact_dir, "package-archive.kdl" });
    defer allocator.free(package_meta_path);

    if (!try isStored(ctx, staging_cache_dir) or !try isStored(ctx, archive_cache_path)) return null;

    const meta = readPackageArchiveMetadata(allocator, package_meta_path) catch |err| switch (err) {
        error.InvalidInput, error.FileSystem => {
            ctx.debug("ignoring a cached package whose metadata is damaged: {s} ({s})", .{ package_meta_path, @errorName(err) });
            return null;
        },
        else => return ctx.failFmt(err, package_meta_path, "failed to read cached package metadata ({s})", .{@errorName(err)}),
    };
    defer allocator.free(meta.archive_basename);
    defer if (!hit) {
        allocator.free(meta.content_hash);
        allocator.free(meta.archive_hash);
        allocator.free(meta.signature);
    };

    try replaceTreeFromCache(allocator, ctx, staging_cache_dir, staging_dir);
    const archive_path = try std.fs.path.join(allocator, &.{ output_dir, meta.archive_basename });
    defer if (!hit) allocator.free(archive_path);
    try copyFileReplace(allocator, ctx, archive_cache_path, archive_path);

    // The cached archive can bit-rot or otherwise diverge from the metadata
    // recorded when it was stored. Re-verify before handing back a
    // hash/signature pair that might not match the bytes just restored,
    // mirroring the check storePackageArchiveForKey already does on write.
    const actual_hash = hash.calculateFileHash(ctx, archive_path) catch |err| return ctx.remap(err, mapHashError(err));
    defer allocator.free(actual_hash);
    // Treat a corrupted/stale cache entry as a miss so the caller rebuilds it
    // fresh instead of trusting a mismatched hash/signature pair. The stale
    // file at archive_path is harmlessly overwritten by the rebuild that
    // follows.
    if (!std.mem.eql(u8, actual_hash, meta.archive_hash)) return null;

    hit = true;
    return RestoredPackageArchive{
        .record = record,
        .archive_path = archive_path,
        .content_hash = meta.content_hash,
        .archive_hash = meta.archive_hash,
        .signature = meta.signature,
    };
}

fn fileHasHash(ctx: *mere.Context, path: []const u8, expected: []const u8) CacheError!bool {
    if (!try isStored(ctx, path)) return false;
    const actual = hash.calculateFileHash(ctx, path) catch |err| return ctx.remap(err, mapHashError(err));
    defer ctx.allocator.free(actual);
    return std.mem.eql(u8, actual, expected);
}

fn keyHexFilename(key_hex: []const u8) []const u8 {
    return key_hex;
}

fn appendRecipeVars(
    writer: *std.Io.Writer,
    parsed_recipe: *const recipe.Recipe,
) CacheError!void {
    writer.writeAll("vars\n") catch return error.OutOfMemory;
    for (parsed_recipe.vars.items) |kv| {
        writer.print("{s}={s}\n", .{ kv.key, kv.value }) catch return error.OutOfMemory;
    }
}

fn appendKvList(
    writer: *std.Io.Writer,
    prefix: []const u8,
    kvs: []const recipe.KV,
) CacheError!void {
    for (kvs) |kv| {
        writer.print("{s}.{s}={s}\n", .{ prefix, kv.key, kv.value }) catch return error.OutOfMemory;
    }
}

fn appendSourceInputs(
    allocator: std.mem.Allocator,
    ctx: *mere.Context,
    writer: *std.Io.Writer,
    recipe_dir: []const u8,
    parsed_recipe: *const recipe.Recipe,
) CacheError!void {
    const vars_ptr = if (parsed_recipe.vars.items.len > 0) &parsed_recipe.vars else null;
    for (parsed_recipe.sources.items, 0..) |src, idx| {
        const expanded = recipe.interpolate(allocator, ctx, src.url, parsed_recipe, vars_ptr) catch |err| {
            return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                else => error.InvalidInput,
            };
        };
        defer allocator.free(expanded);

        writer.print("source[{d}].url={s}\n", .{ idx, expanded }) catch return error.OutOfMemory;
        writer.print("source[{d}].blake3={s}\n", .{ idx, src.blake3 orelse "" }) catch return error.OutOfMemory;
        writer.print("source[{d}].save_as={s}\n", .{ idx, src.save_as orelse "" }) catch return error.OutOfMemory;

        if (std.mem.indexOf(u8, expanded, "://") == null and recipe_dir.len > 0) {
            const local_path = try std.fs.path.join(allocator, &.{ recipe_dir, expanded });
            defer allocator.free(local_path);
            const file_hash = hash.calculateFileHash(ctx, local_path) catch |err| {
                return mapHashError(err);
            };
            defer allocator.free(file_hash);
            writer.print("source[{d}].local_hash={s}\n", .{ idx, file_hash }) catch return error.OutOfMemory;
        }
    }
}

fn appendRecipeCompanionInputs(
    ctx: *mere.Context,
    writer: *std.Io.Writer,
    recipe_dir: []const u8,
) CacheError!void {
    if (recipe_dir.len == 0) {
        writer.writeAll("companions=none\n") catch return error.OutOfMemory;
        return;
    }

    const io = path_mod.currentIo();
    var dir = path_mod.openExistingDir(recipe_dir) catch |err| {
        return mapFsError(err);
    };
    defer dir.close(io);

    var names: std.ArrayList([]const u8) = .empty;
    defer {
        for (names.items) |name| ctx.allocator.free(name);
        names.deinit(ctx.allocator);
    }

    var iter = dir.iterate();
    while (true) {
        const entry = iter.next(io) catch |err| {
            return mapFsError(err);
        } orelse break;

        switch (entry.kind) {
            .file, .sym_link => {},
            else => continue,
        }
        if (std.mem.eql(u8, entry.name, "recipe.kdl")) continue;
        const owned = try ctx.allocator.dupe(u8, entry.name);
        errdefer ctx.allocator.free(owned);
        try names.append(ctx.allocator, owned);
    }

    std.mem.sort([]const u8, names.items, {}, lessThan);

    var target_buf: [std.fs.max_path_bytes]u8 = undefined;
    for (names.items) |name| {
        const abs_path = try std.fs.path.join(ctx.allocator, &.{ recipe_dir, name });
        defer ctx.allocator.free(abs_path);

        if (std.Io.Dir.readLinkAbsolute(io, abs_path, &target_buf)) |target_len| {
            writer.print("companion.symlink.{s}={s}\n", .{ name, target_buf[0..target_len] }) catch return error.OutOfMemory;
            continue;
        } else |_| {}

        const file_hash = hash.calculateFileHash(ctx, abs_path) catch |err| {
            return mapHashError(err);
        };
        defer ctx.allocator.free(file_hash);
        writer.print("companion.file.{s}={s}\n", .{ name, file_hash }) catch return error.OutOfMemory;
    }
}

fn computeActualSubpath(
    allocator: std.mem.Allocator,
    src_dir: []const u8,
    actual_path: ?[]const u8,
) CacheError!?[]const u8 {
    const ap = actual_path orelse return null;
    if (std.mem.eql(u8, ap, src_dir)) return null;
    if (!std.mem.startsWith(u8, ap, src_dir)) return error.InvalidInput;
    if (ap.len <= src_dir.len + 1) return error.InvalidInput;
    return allocator.dupe(u8, ap[src_dir.len + 1 ..]) catch error.OutOfMemory;
}

fn ensurePath(ctx: *mere.Context, path: []const u8) CacheError!void {
    var dir = path_mod.makePathAndOpenDir(path) catch |err|
        return ctx.failFmt(mapFsError(err), path, "failed to create or open directory ({s})", .{@errorName(err)});
    dir.close(path_mod.currentIo());
}

fn dirExists(path: []const u8) bool {
    std.Io.Dir.accessAbsolute(path_mod.currentIo(), path, .{}) catch return false;
    return true;
}

/// Whether the cache holds `path`. Not being able to tell is a failure, since
/// taking it for a miss would hide why the entry cannot be used.
fn isStored(ctx: *mere.Context, path: []const u8) CacheError!bool {
    std.Io.Dir.accessAbsolute(path_mod.currentIo(), path, .{}) catch |err| {
        if (err == error.FileNotFound) return false;
        return ctx.failFmt(mapFsError(err), path, "failed to look in the build cache ({s})", .{@errorName(err)});
    };
    return true;
}

fn fileExists(path: []const u8) bool {
    std.Io.Dir.accessAbsolute(path_mod.currentIo(), path, .{}) catch return false;
    return true;
}

/// Replace a small cache file whole, so that an interrupted build never
/// leaves one cut short.
fn writeCacheFile(ctx: *mere.Context, file_path: []const u8, content: []const u8) CacheError!void {
    var parent = publish.openParent(file_path) catch |err|
        return ctx.failFmt(mapFsError(err), file_path, "failed to open its directory ({s})", .{@errorName(err)});
    defer parent.close();
    _ = publish.replaceFile(ctx, parent.dir, parent.name, content, .{}) catch |err|
        return ctx.failFmt(mapFsError(err), file_path, "failed to write cache file ({s})", .{@errorName(err)});
}

fn writeArtifactMetadata(
    ctx: *mere.Context,
    metadata_path: []const u8,
    kind: ArtifactKind,
    artifact_digest_hex: []const u8,
) CacheError!void {
    const io = path_mod.currentIo();
    var buf: [384]u8 = undefined;
    const content = std.mem.print(&buf, "kind \"{s}\"\nartifact_digest \"{s}\"\ncreated_at_unix {d}\n", .{
        kind.asString(),
        artifact_digest_hex,
        std.Io.Clock.real.now(io).toSeconds(),
    }) catch {
        return error.OutOfMemory;
    };
    try writeCacheFile(ctx, metadata_path, content);
}

/// The last line of split-stage metadata. Metadata without it was cut short, or
/// written by an earlier release that could cut it short.
const split_stage_end = "end\n";

fn writeSplitStageMetadata(
    ctx: *mere.Context,
    allocator: std.mem.Allocator,
    metadata_path: []const u8,
    staged_packages: []const split_staging.StagedPackage,
) CacheError!void {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(allocator);
    var out_buf: std.Io.Writer.Allocating = .fromArrayList(allocator, &buf);
    const out = &out_buf.writer;

    for (staged_packages) |staged| {
        // Recipes that list the same packages in another order share this file,
        // so each is recorded by name, which is that of its directory.
        out.print("package \"{s}\"\n", .{std.fs.path.basename(staged.staging_dir)}) catch return error.OutOfMemory;
        for (staged.copied_files) |rel_path| {
            out.print("file \"{s}\"\n", .{rel_path}) catch return error.OutOfMemory;
        }
    }
    out.writeAll(split_stage_end) catch return error.OutOfMemory;

    buf = out_buf.toArrayList();
    try writeCacheFile(ctx, metadata_path, buf.items);
}

fn writePackageArchiveMetadata(
    ctx: *mere.Context,
    allocator: std.mem.Allocator,
    metadata_path: []const u8,
    archive_basename: []const u8,
    content_hash: []const u8,
    archive_hash: []const u8,
    signature: []const u8,
) CacheError!void {
    const io = path_mod.currentIo();
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(allocator);
    var out_buf: std.Io.Writer.Allocating = .fromArrayList(allocator, &buf);
    const out = &out_buf.writer;
    const signature_hex = allocator.print("{x}", .{signature}) catch {
        return error.OutOfMemory;
    };
    defer allocator.free(signature_hex);
    out.print("archive \"{s}\"\n", .{archive_basename}) catch return error.OutOfMemory;
    out.print("content_hash \"{s}\"\n", .{content_hash}) catch return error.OutOfMemory;
    out.print("archive_hash \"{s}\"\n", .{archive_hash}) catch return error.OutOfMemory;
    out.print("signature_hex \"{s}\"\n", .{signature_hex}) catch return error.OutOfMemory;
    out.print("created_at_unix {d}\n", .{std.Io.Clock.real.now(io).toSeconds()}) catch return error.OutOfMemory;

    buf = out_buf.toArrayList();
    try writeCacheFile(ctx, metadata_path, buf.items);
}

/// Whether a record of `kind` always has an `actual_subpath`, which is empty
/// when the whole tree is meant. One without it was cut short.
fn recordsSubpath(kind: ArtifactKind) bool {
    return kind == .source_unpack;
}

fn writeKeyRecord(
    ctx: *mere.Context,
    allocator: std.mem.Allocator,
    key_path: []const u8,
    kind: ArtifactKind,
    key_hex: []const u8,
    artifact_digest_hex: []const u8,
    actual_subpath: ?[]const u8,
) CacheError!void {
    const io = path_mod.currentIo();
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(allocator);
    var out_buf: std.Io.Writer.Allocating = .fromArrayList(allocator, &buf);
    const out = &out_buf.writer;
    out.print("kind \"{s}\"\n", .{kind.asString()}) catch return error.OutOfMemory;
    out.print("key \"{s}\"\n", .{key_hex}) catch return error.OutOfMemory;
    out.print("artifact_digest \"{s}\"\n", .{artifact_digest_hex}) catch return error.OutOfMemory;
    if (recordsSubpath(kind)) {
        out.print("actual_subpath \"{s}\"\n", .{actual_subpath orelse ""}) catch return error.OutOfMemory;
    }
    out.print("recorded_at_unix {d}\n", .{std.Io.Clock.real.now(io).toSeconds()}) catch return error.OutOfMemory;
    buf = out_buf.toArrayList();
    try writeCacheFile(ctx, key_path, buf.items);
}

/// The record at `key_path`, or null when there is none or it is damaged. An
/// interrupted build can leave one cut short; it is removed, and the rebuild
/// that follows a miss writes it again.
fn usableKeyRecord(allocator: std.mem.Allocator, ctx: *mere.Context, kind: ArtifactKind, key_hex: []const u8, key_path: []const u8) CacheError!?CacheRecord {
    if (!try isStored(ctx, key_path)) return null;
    return readKeyRecord(allocator, kind, key_path) catch |err| switch (err) {
        error.InvalidInput, error.FileSystem => {
            ctx.debug("removing a damaged cache key record: {s} ({s})", .{ key_path, @errorName(err) });
            _ = try invalidateKey(allocator, ctx, kind, key_hex);
            return null;
        },
        else => return ctx.failFmt(err, key_path, "failed to read cache key record ({s})", .{@errorName(err)}),
    };
}

fn readKeyRecord(
    allocator: std.mem.Allocator,
    kind: ArtifactKind,
    key_path: []const u8,
) CacheError!CacheRecord {
    const io = path_mod.currentIo();
    var file = path_mod.openExistingFile(key_path) catch |err| return mapFsError(err);
    defer file.close(io);
    var reader = file.reader(io, &.{});
    const content = reader.interface.allocRemaining(allocator, .limited(4096)) catch |err| return mapFsError(err);
    defer allocator.free(content);

    // A record ends with a whole line unless it was cut short.
    if (!std.mem.endsWith(u8, content, "\n")) return error.InvalidInput;

    var file_kind: ?[]const u8 = null;
    var key_hex: ?[]const u8 = null;
    var artifact_digest_hex: ?[]const u8 = null;
    var actual_subpath: ?[]const u8 = null;
    errdefer {
        if (file_kind) |value| allocator.free(value);
        if (key_hex) |value| allocator.free(value);
        if (artifact_digest_hex) |value| allocator.free(value);
        if (actual_subpath) |value| allocator.free(value);
    }

    var lines = std.mem.tokenizeScalar(u8, content, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "kind ")) {
            try setQuotedValue(allocator, &file_kind, line);
        } else if (std.mem.startsWith(u8, line, "key ")) {
            try setQuotedValue(allocator, &key_hex, line);
        } else if (std.mem.startsWith(u8, line, "artifact_digest ")) {
            try setQuotedValue(allocator, &artifact_digest_hex, line);
        } else if (std.mem.startsWith(u8, line, "actual_subpath ")) {
            try setQuotedValue(allocator, &actual_subpath, line);
        }
    }

    const parsed_kind = file_kind orelse return error.InvalidInput;
    if (!std.mem.eql(u8, parsed_kind, kind.asString())) return error.InvalidInput;
    if (recordsSubpath(kind)) {
        const subpath = actual_subpath orelse return error.InvalidInput;
        if (subpath.len == 0) {
            allocator.free(subpath);
            actual_subpath = null;
        }
    }

    const record = CacheRecord{
        .kind = kind,
        .key_hex = key_hex orelse return error.InvalidInput,
        .artifact_digest_hex = artifact_digest_hex orelse return error.InvalidInput,
        .actual_subpath = actual_subpath,
        .allocator = allocator,
    };
    allocator.free(parsed_kind);
    return record;
}

/// Add the packages in the split-stage metadata at `metadata_path` to
/// `staged_packages`. Metadata that is missing, cut short or otherwise damaged
/// gives InvalidInput or FileSystem, and may have added some of them.
fn readSplitStageMetadata(
    allocator: std.mem.Allocator,
    ctx: *mere.Context,
    metadata_path: []const u8,
    workspace_recipe_root: []const u8,
    packages: []const recipe.BuildArtifact,
    staged_packages: *std.ArrayList(split_staging.StagedPackage),
) CacheError!void {
    const io = path_mod.currentIo();
    const content = std.Io.Dir.cwd().readFileAlloc(io, metadata_path, allocator, .limited(max_split_stage_metadata)) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return ctx.failFmt(mapFsError(err), metadata_path, "failed to read split-stage metadata ({s})", .{@errorName(err)});
    };
    defer allocator.free(content);

    const complete = std.mem.eql(u8, content, split_stage_end) or std.mem.endsWith(u8, content, "\n" ++ split_stage_end);
    if (!complete) return ctx.fail(error.InvalidInput, metadata_path, "it was cut short");

    var pkg_index: ?usize = null;
    var copied: std.ArrayList([]const u8) = .empty;
    defer {
        for (copied.items) |item| allocator.free(item);
        copied.deinit(allocator);
    }

    var lines = std.mem.tokenizeScalar(u8, content[0 .. content.len - split_stage_end.len], '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "package ")) {
            if (pkg_index) |index| try appendRestoredStagedPackage(allocator, workspace_recipe_root, packages, index, &copied, staged_packages);
            pkg_index = for (packages, 0..) |package, index| {
                if (namesPackage(line, stagedName(package))) break index;
            } else return ctx.failFmt(error.InvalidInput, metadata_path, "the recipe has no package of '{s}'", .{line});
        } else if (pkg_index != null and std.mem.startsWith(u8, line, "file ")) {
            const rel_path = parseQuotedValue(allocator, line) catch |err| {
                if (err == error.OutOfMemory) return err;
                return ctx.failFmt(err, metadata_path, "'{s}' names no file", .{line});
            };
            errdefer allocator.free(rel_path);
            try copied.append(allocator, rel_path);
        } else {
            return ctx.failFmt(error.InvalidInput, metadata_path, "unexpected line '{s}'", .{line});
        }
    }
    if (pkg_index) |index| try appendRestoredStagedPackage(allocator, workspace_recipe_root, packages, index, &copied, staged_packages);
}

const max_split_stage_metadata = 64 * 1024 * 1024;

const PackageArchiveMetadata = struct {
    archive_basename: []const u8,
    content_hash: []const u8,
    archive_hash: []const u8,
    signature: []u8,
};

fn readPackageArchiveMetadata(
    allocator: std.mem.Allocator,
    metadata_path: []const u8,
) CacheError!PackageArchiveMetadata {
    const io = path_mod.currentIo();
    var file = path_mod.openExistingFile(metadata_path) catch |err| return mapFsError(err);
    defer file.close(io);
    var reader = file.reader(io, &.{});
    const content = reader.interface.allocRemaining(allocator, .limited(16 * 1024)) catch |err| return mapFsError(err);
    defer allocator.free(content);

    var archive_basename: ?[]const u8 = null;
    var content_hash: ?[]const u8 = null;
    var archive_hash: ?[]const u8 = null;
    var signature_hex: ?[]const u8 = null;
    errdefer {
        if (archive_basename) |value| allocator.free(value);
        if (content_hash) |value| allocator.free(value);
        if (archive_hash) |value| allocator.free(value);
        if (signature_hex) |value| allocator.free(value);
    }

    var lines = std.mem.tokenizeScalar(u8, content, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "archive ")) {
            try setQuotedValue(allocator, &archive_basename, line);
        } else if (std.mem.startsWith(u8, line, "content_hash ")) {
            try setQuotedValue(allocator, &content_hash, line);
        } else if (std.mem.startsWith(u8, line, "archive_hash ")) {
            try setQuotedValue(allocator, &archive_hash, line);
        } else if (std.mem.startsWith(u8, line, "signature_hex ")) {
            try setQuotedValue(allocator, &signature_hex, line);
        }
    }

    const sig_hex = signature_hex orelse return error.InvalidInput;
    if (sig_hex.len % 2 != 0) return error.InvalidInput;
    const signature = try allocator.alloc(u8, sig_hex.len / 2);
    errdefer allocator.free(signature);
    _ = std.fmt.hexToBytes(signature, sig_hex) catch |err| switch (err) {
        error.InvalidCharacter, error.InvalidLength, error.NoSpaceLeft => return error.InvalidInput,
    };

    const metadata = PackageArchiveMetadata{
        .archive_basename = archive_basename orelse return error.InvalidInput,
        .content_hash = content_hash orelse return error.InvalidInput,
        .archive_hash = archive_hash orelse return error.InvalidInput,
        .signature = signature,
    };
    allocator.free(sig_hex);
    return metadata;
}

/// The name of the directory `package` is staged in.
fn stagedName(package: recipe.BuildArtifact) []const u8 {
    return if (package.name.len > 0) package.name else "pkg";
}

/// Whether `line` is `package "<name>"`.
fn namesPackage(line: []const u8, name: []const u8) bool {
    const rest = std.mem.cutPrefix(u8, line, "package \"") orelse return false;
    const found = std.mem.cutSuffix(u8, rest, "\"") orelse return false;
    return std.mem.eql(u8, found, name);
}

/// Add the package at `pkg_index` with the files in `copied`, which is left
/// empty.
fn appendRestoredStagedPackage(
    allocator: std.mem.Allocator,
    workspace_recipe_root: []const u8,
    packages: []const recipe.BuildArtifact,
    pkg_index: usize,
    copied: *std.ArrayList([]const u8),
    staged_packages: *std.ArrayList(split_staging.StagedPackage),
) CacheError!void {
    const staging_dir = try std.fs.path.join(allocator, &.{ workspace_recipe_root, "pkg", stagedName(packages[pkg_index]) });
    errdefer allocator.free(staging_dir);

    try staged_packages.ensureUnusedCapacity(allocator, 1);
    staged_packages.appendAssumeCapacity(.{
        .pkg_index = pkg_index,
        .staging_dir = staging_dir,
        .copied_files = try copied.toOwnedSlice(allocator),
    });
}

fn computeSigningKeyHash(ctx: *mere.Context) CacheError![]const u8 {
    const key_path = ctx.signing_key_path orelse blk: {
        const home = ctx.home_dir orelse return error.InvalidInput;
        break :blk try ctx.allocator.print("{s}/.mere/keys/mere.key", .{home});
    };
    const owns_key_path = ctx.signing_key_path == null;
    defer if (owns_key_path) ctx.allocator.free(key_path);

    std.Io.Dir.accessAbsolute(path_mod.currentIo(), key_path, .{}) catch |err| switch (err) {
        error.FileNotFound => return ctx.fail(error.MissingSigningKey, key_path, "development signing key is missing; generate it with `mere dev key generate`"),
        else => return ctx.failFmt(mapFsError(err), key_path, "failed to look for the development signing key ({s})", .{@errorName(err)}),
    };

    return hash.calculateFileHash(ctx, key_path) catch |err| return ctx.remap(err, mapHashError(err));
}

test "computePhaseStepKey separates phases run with and without network access" {
    const allocator = std.testing.allocator;
    const args = .{ "build", "make", &[_]recipe.KV{}, &[_]recipe.KV{}, "src-hash", "profile-hash", "/work/build-src" };

    const allowed = try @call(.auto, computePhaseStepKey, .{allocator} ++ args ++ .{false});
    defer allocator.free(allowed);
    const denied = try @call(.auto, computePhaseStepKey, .{allocator} ++ args ++ .{true});
    defer allocator.free(denied);
    const denied_again = try @call(.auto, computePhaseStepKey, .{allocator} ++ args ++ .{true});
    defer allocator.free(denied_again);

    // A phase restored from a run that had network access would hide a download
    // that a no-network run cannot make.
    try std.testing.expect(!std.mem.eql(u8, allowed, denied));
    try std.testing.expectEqualStrings(denied, denied_again);
}

test "computePackageArchiveKey reports a missing signing key distinctly" {
    var test_env = try test_helpers.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const ctx = &test_env.ctx;
    const key_path = try std.fs.path.join(ctx.allocator, &.{ test_env.path, ".mere", "keys", "mere.key" });
    defer ctx.allocator.free(key_path);
    try std.Io.Dir.deleteFileAbsolute(path_mod.currentIo(), key_path);

    var parsed_recipe = try recipe.parse(ctx,
        \\recipe {
        \\  name "demo"
        \\  version "1.0.0"
        \\  release 1
        \\}
        \\build { script "true" }
        \\package "demo" { files "usr/bin/*" }
    );
    defer parsed_recipe.deinit();

    try std.testing.expectError(
        error.MissingSigningKey,
        computePackageArchiveKey(
            ctx.allocator,
            ctx,
            &parsed_recipe,
            &parsed_recipe.packages.items[0],
            "staging-hash",
            &.{},
        ),
    );

    const diagnostic = ctx.getDiagnosticContext();
    try std.testing.expectEqualStrings(key_path, diagnostic.subject.?);
    try std.testing.expect(std.mem.indexOf(u8, diagnostic.details.?, "mere dev key generate") != null);
}

fn copyFileReplace(allocator: std.mem.Allocator, ctx: *mere.Context, src_path: []const u8, dest_path: []const u8) CacheError!void {
    const dest_parent = std.fs.path.dirname(dest_path) orelse return error.InvalidInput;
    const io = path_mod.currentIo();
    try ensurePath(ctx, dest_parent);
    std.Io.Dir.deleteFileAbsolute(io, dest_path) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return ctx.failFmt(mapFsError(err), dest_path, "failed to remove the file being replaced ({s})", .{@errorName(err)}),
    };
    std.Io.Dir.copyFileAbsolute(src_path, dest_path, io, .{}) catch |err| {
        try expectReadable(allocator, ctx, src_path, .file);
        return ctx.failFmt(mapFsError(err), dest_path, "failed to copy {s} ({s})", .{ src_path, @errorName(err) });
    };
    copyFileTimes(src_path, dest_path) catch |err|
        return ctx.failFmt(err, dest_path, "failed to copy the timestamps of {s} ({s})", .{ src_path, @errorName(err) });
}

/// Fail naming the first path in the tree at `path` that cannot be read. A
/// failed copy does not say which path it stopped at, or why.
fn expectReadable(allocator: std.mem.Allocator, ctx: *mere.Context, path: []const u8, kind: std.Io.File.Kind) CacheError!void {
    const io = path_mod.currentIo();
    switch (kind) {
        .file => {
            var file = path_mod.openExistingFile(path) catch |err|
                return ctx.failFmt(mapFsError(err), path, "failed to read it ({s})", .{@errorName(err)});
            file.close(io);
        },
        .directory => {
            var dir = path_mod.openExistingDir(path) catch |err|
                return ctx.failFmt(mapFsError(err), path, "failed to read it ({s})", .{@errorName(err)});
            defer dir.close(io);
            var entries = dir.iterate();
            while (entries.next(io) catch |err|
                return ctx.failFmt(mapFsError(err), path, "failed to list it ({s})", .{@errorName(err)})) |entry|
            {
                const entry_path = try std.fs.path.join(allocator, &.{ path, entry.name });
                defer allocator.free(entry_path);
                try expectReadable(allocator, ctx, entry_path, entry.kind);
            }
        },
        else => _ = std.Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch |err|
            return ctx.failFmt(mapFsError(err), path, "failed to inspect it ({s})", .{@errorName(err)}),
    }
}

/// Set `slot` to the quoted value in `line`, freeing one it already holds.
fn setQuotedValue(allocator: std.mem.Allocator, slot: *?[]const u8, line: []const u8) CacheError!void {
    const value = try parseQuotedValue(allocator, line);
    if (slot.*) |old| allocator.free(old);
    slot.* = value;
}

/// The value between the first and last quotes in `line`. Quotes inside it are
/// written as they are, so it may hold some.
fn parseQuotedValue(allocator: std.mem.Allocator, line: []const u8) CacheError![]const u8 {
    const first = std.mem.indexOfScalar(u8, line, '"') orelse return error.InvalidInput;
    const rest = line[first + 1 ..];
    const last = std.mem.lastIndexOfScalar(u8, rest, '"') orelse return error.InvalidInput;
    return allocator.dupe(u8, rest[0..last]) catch error.OutOfMemory;
}

fn replaceTreeFromCache(
    allocator: std.mem.Allocator,
    ctx: *mere.Context,
    src_dir: []const u8,
    dest_dir: []const u8,
) CacheError!void {
    const parent_dir = std.fs.path.dirname(dest_dir) orelse return error.InvalidInput;
    const io = path_mod.currentIo();
    try ensurePath(ctx, parent_dir);

    var rand_bytes: [8]u8 = undefined;
    io.random(&rand_bytes);
    const rand_hex = std.fmt.bytesToHex(rand_bytes[0..], .lower);
    const tmp_dir = allocator.print("{s}.tmp-{s}", .{ dest_dir, rand_hex }) catch |err| {
        return ctx.failFmt(error.OutOfMemory, dest_dir, "failed to allocate temporary cache restore dir path ({s})", .{@errorName(err)});
    };
    defer allocator.free(tmp_dir);
    errdefer {
        if (std.fs.path.dirname(tmp_dir)) |tmp_parent| {
            const tmp_base = std.fs.path.basename(tmp_dir);
            if (path_mod.openExistingDir(tmp_parent)) |parent| {
                var owned = parent;
                defer owned.close(io);
                ctx.ignore(owned.deleteTree(io, tmp_base), "removing a partial cache restore");
            } else |_| {}
        }
    }

    if (dirExists(tmp_dir)) {
        const tmp_parent = std.fs.path.dirname(tmp_dir) orelse return error.InvalidInput;
        const tmp_base = std.fs.path.basename(tmp_dir);
        var parent = path_mod.openExistingDir(tmp_parent) catch |err| switch (err) {
            error.FileNotFound => return error.InvalidInput,
            else => return mapFsError(err),
        };
        defer parent.close(io);
        parent.deleteTree(io, tmp_base) catch |err| {
            return ctx.failFmt(mapFsError(err), tmp_dir, "failed to clear stale temporary cache restore dir ({s})", .{@errorName(err)});
        };
    }
    try ensurePath(ctx, tmp_dir);
    try copyTreeContents(allocator, ctx, src_dir, tmp_dir);

    if (!dirExists(dest_dir)) {
        std.Io.Dir.renameAbsolute(tmp_dir, dest_dir, io) catch |err| {
            return ctx.failFmt(mapFsError(err), dest_dir, "failed to publish restored cache dir ({s})", .{@errorName(err)});
        };
        return;
    }

    try exchangePaths(allocator, dest_dir, tmp_dir);
    {
        const tmp_parent = std.fs.path.dirname(tmp_dir) orelse return error.InvalidInput;
        const tmp_base = std.fs.path.basename(tmp_dir);
        var parent = path_mod.openExistingDir(tmp_parent) catch |err| return mapFsError(err);
        defer parent.close(io);
        parent.deleteTree(io, tmp_base) catch |err| {
            return ctx.failFmt(mapFsError(err), tmp_dir, "failed to clean replaced cache restore temp dir ({s})", .{@errorName(err)});
        };
    }
}

fn copyTreeAtomic(
    allocator: std.mem.Allocator,
    ctx: *mere.Context,
    src_dir: []const u8,
    dest_dir: []const u8,
) CacheError!void {
    const parent_dir = std.fs.path.dirname(dest_dir) orelse return error.InvalidInput;
    const io = path_mod.currentIo();
    try ensurePath(ctx, parent_dir);

    var rand_bytes: [8]u8 = undefined;
    io.random(&rand_bytes);
    const rand_hex = std.fmt.bytesToHex(rand_bytes[0..], .lower);
    const tmp_dir = allocator.print("{s}.tmp-{s}", .{ dest_dir, rand_hex }) catch |err| {
        return ctx.failFmt(error.OutOfMemory, dest_dir, "failed to allocate temporary cache dir path ({s})", .{@errorName(err)});
    };
    defer allocator.free(tmp_dir);
    errdefer {
        if (std.fs.path.dirname(tmp_dir)) |tmp_parent| {
            const tmp_base = std.fs.path.basename(tmp_dir);
            if (path_mod.openExistingDir(tmp_parent)) |parent| {
                var owned = parent;
                defer owned.close(io);
                ctx.ignore(owned.deleteTree(io, tmp_base), "removing a partial cache copy");
            } else |_| {}
        }
    }

    if (dirExists(tmp_dir)) {
        const tmp_parent = std.fs.path.dirname(tmp_dir) orelse return error.InvalidInput;
        const tmp_base = std.fs.path.basename(tmp_dir);
        var parent = path_mod.openExistingDir(tmp_parent) catch |err| switch (err) {
            error.FileNotFound => return error.InvalidInput,
            else => return mapFsError(err),
        };
        defer parent.close(io);
        parent.deleteTree(io, tmp_base) catch |err| {
            return ctx.failFmt(mapFsError(err), tmp_dir, "failed to clear stale temporary cache dir ({s})", .{@errorName(err)});
        };
    }
    try ensurePath(ctx, tmp_dir);
    copyTreeContents(allocator, ctx, src_dir, tmp_dir) catch |err| {
        return err;
    };
    std.Io.Dir.renameAbsolute(tmp_dir, dest_dir, io) catch |err| {
        return ctx.failFmt(mapFsError(err), dest_dir, "failed to publish temporary cache dir ({s})", .{@errorName(err)});
    };
}

fn copyTreeContents(
    allocator: std.mem.Allocator,
    ctx: *mere.Context,
    src_dir: []const u8,
    dest_dir: []const u8,
) CacheError!void {
    try ensurePath(ctx, dest_dir);

    const src_contents = std.fs.path.join(allocator, &.{ src_dir, "." }) catch |err| {
        return ctx.failFmt(error.OutOfMemory, src_dir, "failed to build source path for cache tree copy ({s})", .{@errorName(err)});
    };
    defer allocator.free(src_contents);

    var child = std.process.spawn(path_mod.currentIo(), .{
        .argv = &.{ "/bin/cp", "-a", src_contents, dest_dir },
        .stdin = .ignore,
        .stdout = .inherit,
        .stderr = .inherit,
    }) catch |err| switch (err) {
        error.OutOfMemory => {
            return ctx.failFmt(error.OutOfMemory, src_dir, "failed to spawn cache tree copy process ({s})", .{@errorName(err)});
        },
        else => {
            return ctx.failFmt(error.FileSystem, src_dir, "failed to spawn cache tree copy process ({s})", .{@errorName(err)});
        },
    };
    defer child.kill(path_mod.currentIo());

    switch (child.wait(path_mod.currentIo()) catch |err| switch (err) {
        else => {
            return ctx.failFmt(error.FileSystem, src_dir, "failed while waiting for cache tree copy process ({s})", .{@errorName(err)});
        },
    }) {
        .exited => |code| {
            if (code != 0) {
                try expectReadable(allocator, ctx, src_dir, .directory);
                return ctx.failFmt(error.FileSystem, src_dir, "cache tree copy process exited with status {d}", .{code});
            }
        },
        else => |term| {
            return ctx.failFmt(error.FileSystem, src_dir, "cache tree copy process terminated abnormally: {any} (dest {s})", .{ term, dest_dir });
        },
    }
}

fn copyFileTimes(src_path: []const u8, dest_path: []const u8) CacheError!void {
    const io = path_mod.currentIo();
    var src_file = std.Io.Dir.openFileAbsolute(io, src_path, .{}) catch |err| {
        return mapFsError(err);
    };
    defer src_file.close(io);
    const stat = src_file.stat(io) catch |err| {
        return mapFsError(err);
    };

    var dest_file = std.Io.Dir.openFileAbsolute(io, dest_path, .{ .mode = .read_write }) catch |err| {
        return mapFsError(err);
    };
    defer dest_file.close(io);
    dest_file.setTimestamps(io, .{
        .access_timestamp = .init(stat.atime),
        .modify_timestamp = .init(stat.mtime),
    }) catch |err| {
        return mapFsError(err);
    };
}

fn exchangePaths(allocator: std.mem.Allocator, left_path: []const u8, right_path: []const u8) CacheError!void {
    const left_z = allocator.dupeSentinel(u8, left_path, 0) catch return error.OutOfMemory;
    defer allocator.free(left_z);
    const right_z = allocator.dupeSentinel(u8, right_path, 0) catch return error.OutOfMemory;
    defer allocator.free(right_z);

    switch (std.os.linux.errno(std.os.linux.renameat2(
        std.os.linux.AT.FDCWD,
        left_z,
        std.os.linux.AT.FDCWD,
        right_z,
        .{ .EXCHANGE = true },
    ))) {
        .SUCCESS => {},
        .ACCES => return error.PermissionDenied,
        .BUSY => return error.FileSystem,
        .EXIST => return error.FileSystem,
        .INVAL => return error.InvalidInput,
        .IO => return error.FileSystem,
        .ISDIR => return error.InvalidInput,
        .LOOP => return error.InvalidInput,
        .MLINK => return error.FileSystem,
        .NAMETOOLONG => return error.InvalidInput,
        .NOENT => return error.InvalidInput,
        .NOSPC => return error.FileSystem,
        .NOTDIR => return error.InvalidInput,
        .PERM => return error.PermissionDenied,
        .ROFS => return error.PermissionDenied,
        .XDEV => return error.InvalidInput,
        else => return error.FileSystem,
    }
}

fn nsToTimespec(ns: i128) std.posix.timespec {
    return .{
        .sec = std.math.cast(isize, @divFloor(ns, std.time.ns_per_s)) orelse std.math.maxInt(isize),
        .nsec = std.math.cast(isize, @mod(ns, std.time.ns_per_s)) orelse std.math.maxInt(isize),
    };
}

fn mapHashError(err: anyerror) CacheError {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.PermissionDenied => error.PermissionDenied,
        error.InvalidInput => error.InvalidInput,
        else => error.FileSystem,
    };
}

fn mapFsError(err: anyerror) CacheError {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.AccessDenied, error.PermissionDenied => error.PermissionDenied,
        error.BadPathName, error.NameTooLong, error.InvalidUtf8 => error.InvalidInput,
        else => error.FileSystem,
    };
}

fn lessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

test "clearing the build cache says why its lock could not be taken" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }
    const ctx = &test_env.ctx;
    const cache_root = try buildCacheRoot(ctx.allocator, ctx);
    defer ctx.allocator.free(cache_root);
    try std.testing.expect(std.mem.startsWith(u8, cache_root, test_env.path));
    var dir = try path_mod.makePathAndOpenDir(cache_root);
    defer dir.close(path_mod.currentIo());
    try dir.symLink(path_mod.currentIo(), "missing-dir/lock", ".lock", .{});

    try std.testing.expectError(error.FileSystem, clear(ctx.allocator, ctx));
    const record = ctx.diagnostic_context orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings(cache_root, record.subject.?);
    try std.testing.expectEqualStrings("failed to acquire build cache lock (FileNotFound)", record.details.?);
}

test "build_cache stores and restores a source tree" {
    var test_env = try test_helpers.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }
    const io = path_mod.currentIo();

    const src_dir = try std.fs.path.join(test_env.ctx.allocator, &.{ test_env.path, "src-tree" });
    defer test_env.ctx.allocator.free(src_dir);
    {
        var dir = try path_mod.makePathAndOpenDir(src_dir);
        dir.close(io);
    }

    const src_file = try std.fs.path.join(test_env.ctx.allocator, &.{ src_dir, "hello.txt" });
    defer test_env.ctx.allocator.free(src_file);
    var file = try std.Io.Dir.createFileAbsolute(io, src_file, .{});
    defer file.close(io);
    try file.writeStreamingAll(io, "hello");

    var record = try storeDirectoryForKey(test_env.ctx.allocator, &test_env.ctx, .source_fetch, "fetch-key", src_dir, null);
    defer record.deinit();

    const restore_dir = try std.fs.path.join(test_env.ctx.allocator, &.{ test_env.path, "restored-tree" });
    defer test_env.ctx.allocator.free(restore_dir);

    var restored = (try restoreDirectoryForKey(test_env.ctx.allocator, &test_env.ctx, .source_fetch, "fetch-key", restore_dir)).?;
    defer restored.deinit();

    const restored_file = try std.fs.path.join(test_env.ctx.allocator, &.{ restore_dir, "hello.txt" });
    defer test_env.ctx.allocator.free(restored_file);
    const content = try std.Io.Dir.readFileAlloc(std.Io.Dir.cwd(), io, restored_file, test_env.ctx.allocator, .limited(64));
    defer test_env.ctx.allocator.free(content);
    try std.testing.expectEqualStrings("hello", content);
}

test "build_cache restores unpacked actual source subpath" {
    var test_env = try test_helpers.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }
    const io = path_mod.currentIo();

    const src_dir = try std.fs.path.join(test_env.ctx.allocator, &.{ test_env.path, "unpacked-tree" });
    defer test_env.ctx.allocator.free(src_dir);
    const nested_dir = try std.fs.path.join(test_env.ctx.allocator, &.{ src_dir, "pkg-1.0" });
    defer test_env.ctx.allocator.free(nested_dir);
    {
        var dir = try path_mod.makePathAndOpenDir(nested_dir);
        dir.close(io);
    }

    const src_file = try std.fs.path.join(test_env.ctx.allocator, &.{ nested_dir, "hello.txt" });
    defer test_env.ctx.allocator.free(src_file);
    var file = try std.Io.Dir.createFileAbsolute(io, src_file, .{});
    defer file.close(io);
    try file.writeStreamingAll(io, "nested");

    var record = try storeDirectoryForKey(test_env.ctx.allocator, &test_env.ctx, .source_unpack, "unpack-key", src_dir, nested_dir);
    defer record.deinit();

    const restore_dir = try std.fs.path.join(test_env.ctx.allocator, &.{ test_env.path, "restored-unpack" });
    defer test_env.ctx.allocator.free(restore_dir);

    var restored = (try restoreDirectoryForKey(test_env.ctx.allocator, &test_env.ctx, .source_unpack, "unpack-key", restore_dir)).?;
    defer restored.deinit();

    try std.testing.expect(restored.actual_path != null);
    const expected = try std.fs.path.join(test_env.ctx.allocator, &.{ restore_dir, "pkg-1.0" });
    defer test_env.ctx.allocator.free(expected);
    try std.testing.expectEqualStrings(expected, restored.actual_path.?);
}

test "build_cache restore replaces existing destination tree" {
    var test_env = try test_helpers.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }
    const io = path_mod.currentIo();

    const src_dir = try std.fs.path.join(test_env.ctx.allocator, &.{ test_env.path, "replace-src-tree" });
    defer test_env.ctx.allocator.free(src_dir);
    {
        var dir = try path_mod.makePathAndOpenDir(src_dir);
        dir.close(io);
    }

    const src_file = try std.fs.path.join(test_env.ctx.allocator, &.{ src_dir, "fresh.txt" });
    defer test_env.ctx.allocator.free(src_file);
    var src_handle = try std.Io.Dir.createFileAbsolute(io, src_file, .{});
    defer src_handle.close(io);
    try src_handle.writeStreamingAll(io, "fresh");

    var record = try storeDirectoryForKey(test_env.ctx.allocator, &test_env.ctx, .source_fetch, "replace-key", src_dir, null);
    defer record.deinit();

    const restore_dir = try std.fs.path.join(test_env.ctx.allocator, &.{ test_env.path, "replace-dest-tree" });
    defer test_env.ctx.allocator.free(restore_dir);
    {
        var dir = try path_mod.makePathAndOpenDir(restore_dir);
        dir.close(io);
    }

    const stale_file = try std.fs.path.join(test_env.ctx.allocator, &.{ restore_dir, "stale.txt" });
    defer test_env.ctx.allocator.free(stale_file);
    var stale_handle = try std.Io.Dir.createFileAbsolute(io, stale_file, .{});
    defer stale_handle.close(io);
    try stale_handle.writeStreamingAll(io, "stale");

    var restored = (try restoreDirectoryForKey(test_env.ctx.allocator, &test_env.ctx, .source_fetch, "replace-key", restore_dir)).?;
    defer restored.deinit();

    const restored_file = try std.fs.path.join(test_env.ctx.allocator, &.{ restore_dir, "fresh.txt" });
    defer test_env.ctx.allocator.free(restored_file);
    const content = try std.Io.Dir.readFileAlloc(std.Io.Dir.cwd(), io, restored_file, test_env.ctx.allocator, .limited(64));
    defer test_env.ctx.allocator.free(content);
    try std.testing.expectEqualStrings("fresh", content);

    try std.testing.expectError(error.FileNotFound, std.Io.Dir.accessAbsolute(io, stale_file, .{}));
}

test "restorePackageArchiveForKey treats a corrupted cached archive as a cache miss" {
    var test_env = try test_helpers.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }
    const io = path_mod.currentIo();

    const staging_dir = try std.fs.path.join(test_env.ctx.allocator, &.{ test_env.path, "pkg-staging" });
    defer test_env.ctx.allocator.free(staging_dir);
    {
        var dir = try path_mod.makePathAndOpenDir(staging_dir);
        dir.close(io);
    }
    const staged_file = try std.fs.path.join(test_env.ctx.allocator, &.{ staging_dir, "payload.txt" });
    defer test_env.ctx.allocator.free(staged_file);
    {
        var f = try std.Io.Dir.createFileAbsolute(io, staged_file, .{});
        defer f.close(io);
        try f.writeStreamingAll(io, "payload");
    }

    const output_dir = try std.fs.path.join(test_env.ctx.allocator, &.{ test_env.path, "output" });
    defer test_env.ctx.allocator.free(output_dir);
    {
        var dir = try path_mod.makePathAndOpenDir(output_dir);
        dir.close(io);
    }
    const archive_path = try std.fs.path.join(test_env.ctx.allocator, &.{ output_dir, "demo-1.0-1-x86_64.pkg.tar.zst" });
    defer test_env.ctx.allocator.free(archive_path);
    {
        var f = try std.Io.Dir.createFileAbsolute(io, archive_path, .{});
        defer f.close(io);
        try f.writeStreamingAll(io, "archive bytes");
    }

    const real_archive_hash = try hash.calculateFileHash(&test_env.ctx, archive_path);
    defer test_env.ctx.allocator.free(real_archive_hash);

    var record = try storePackageArchiveForKey(
        test_env.ctx.allocator,
        &test_env.ctx,
        "archive-key",
        staging_dir,
        archive_path,
        "content-hash",
        real_archive_hash,
        "signature-bytes",
    );
    defer record.deinit();

    // Corrupt the cached archive bytes directly, simulating bit rot between
    // the original store and this restore.
    const cache_root = try buildCacheRoot(test_env.ctx.allocator, &test_env.ctx);
    defer test_env.ctx.allocator.free(cache_root);
    const cached_archive_path = try std.fs.path.join(test_env.ctx.allocator, &.{ cache_root, "artifacts", record.artifact_digest_hex, "archive.pkg.tar.zst" });
    defer test_env.ctx.allocator.free(cached_archive_path);
    {
        var f = try std.Io.Dir.createFileAbsolute(io, cached_archive_path, .{});
        defer f.close(io);
        try f.writeStreamingAll(io, "corrupted bytes that do not match the recorded archive_hash");
    }

    const restore_staging_dir = try std.fs.path.join(test_env.ctx.allocator, &.{ test_env.path, "pkg-staging-restored" });
    defer test_env.ctx.allocator.free(restore_staging_dir);
    const restore_output_dir = try std.fs.path.join(test_env.ctx.allocator, &.{ test_env.path, "output-restored" });
    defer test_env.ctx.allocator.free(restore_output_dir);

    const restored = try restorePackageArchiveForKey(
        test_env.ctx.allocator,
        &test_env.ctx,
        "archive-key",
        restore_staging_dir,
        restore_output_dir,
    );
    try std.testing.expect(restored == null);
}

test "build_cache restores split-stage metadata larger than 64 KiB" {
    var test_env = try test_helpers.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const kdl_text =
        \\recipe {
        \\    name "large-split"
        \\    version "1.0"
        \\    release 1
        \\    archs "x86_64" "aarch64"
        \\}
        \\build { script "true" }
        \\package "large-split" { files "usr/share/*" }
    ;

    var parsed = try recipe.parse(&test_env.ctx, kdl_text);
    defer parsed.deinit();
    const io = path_mod.currentIo();

    const workspace_root = try std.fs.path.join(test_env.ctx.allocator, &.{ test_env.path, "workspace-large-split" });
    defer test_env.ctx.allocator.free(workspace_root);
    const staging_dir = try std.fs.path.join(test_env.ctx.allocator, &.{ workspace_root, "pkg", "large-split" });
    defer test_env.ctx.allocator.free(staging_dir);
    {
        var dir = try path_mod.makePathAndOpenDir(staging_dir);
        dir.close(io);
    }

    const staged_file = try std.fs.path.join(test_env.ctx.allocator, &.{ staging_dir, "payload.txt" });
    defer test_env.ctx.allocator.free(staged_file);
    var file = try std.Io.Dir.createFileAbsolute(io, staged_file, .{});
    defer file.close(io);
    try file.writeStreamingAll(io, "payload");

    const copied_count: usize = 6000;
    var copied_files = try test_env.ctx.allocator.alloc([]const u8, copied_count);
    errdefer {
        for (copied_files) |rel_path| test_env.ctx.allocator.free(rel_path);
        test_env.ctx.allocator.free(copied_files);
    }
    for (0..copied_count) |i| {
        copied_files[i] = try test_env.ctx.allocator.print("usr/share/path-{d}-with-extra-padding-to-grow-metadata.txt", .{i});
    }

    var staged_packages: std.ArrayList(split_staging.StagedPackage) = .empty;
    defer {
        split_staging.clearStagedPackages(test_env.ctx.allocator, &staged_packages);
        staged_packages.deinit(test_env.ctx.allocator);
    }
    try staged_packages.append(test_env.ctx.allocator, .{
        .pkg_index = 0,
        .staging_dir = try test_env.ctx.allocator.dupe(u8, staging_dir),
        .copied_files = copied_files,
    });

    var stored = try storeSplitStagingForKey(
        test_env.ctx.allocator,
        &test_env.ctx,
        "large-split-key",
        workspace_root,
        staged_packages.items,
    );
    defer stored.deinit();

    split_staging.clearStagedPackages(test_env.ctx.allocator, &staged_packages);

    var restored_packages: std.ArrayList(split_staging.StagedPackage) = .empty;
    defer {
        split_staging.clearStagedPackages(test_env.ctx.allocator, &restored_packages);
        restored_packages.deinit(test_env.ctx.allocator);
    }

    var restored = try restoreSplitStagingForKey(
        test_env.ctx.allocator,
        &test_env.ctx,
        "large-split-key",
        workspace_root,
        parsed.packages.items,
        &restored_packages,
    );
    defer if (restored) |*hit| hit.deinit();

    try std.testing.expect(restored != null);
    try std.testing.expectEqual(@as(usize, 1), restored_packages.items.len);
    try std.testing.expectEqual(copied_count, restored_packages.items[0].copied_files.len);
    try std.testing.expectEqualStrings(
        "usr/share/path-0-with-extra-padding-to-grow-metadata.txt",
        restored_packages.items[0].copied_files[0],
    );
    try std.testing.expectEqualStrings(
        "usr/share/path-5999-with-extra-padding-to-grow-metadata.txt",
        restored_packages.items[0].copied_files[copied_count - 1],
    );
}

test "build_cache gc removes stale key records for missing artifacts" {
    var test_env = try test_helpers.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }
    const io = path_mod.currentIo();

    const src_dir = try std.fs.path.join(test_env.ctx.allocator, &.{ test_env.path, "gc-src" });
    defer test_env.ctx.allocator.free(src_dir);
    {
        var dir = try path_mod.makePathAndOpenDir(src_dir);
        dir.close(io);
    }

    const src_file = try std.fs.path.join(test_env.ctx.allocator, &.{ src_dir, "hello.txt" });
    defer test_env.ctx.allocator.free(src_file);
    var file = try std.Io.Dir.createFileAbsolute(io, src_file, .{});
    defer file.close(io);
    try file.writeStreamingAll(io, "hello");

    var record = try storeDirectoryForKey(test_env.ctx.allocator, &test_env.ctx, .source_fetch, "gc-stale-key", src_dir, null);
    defer record.deinit();

    const cache_root = try buildCacheRoot(test_env.ctx.allocator, &test_env.ctx);
    defer test_env.ctx.allocator.free(cache_root);
    const artifact_dir = try std.fs.path.join(test_env.ctx.allocator, &.{ cache_root, "artifacts", record.artifact_digest_hex });
    defer test_env.ctx.allocator.free(artifact_dir);
    {
        const artifact_parent = std.fs.path.dirname(artifact_dir) orelse unreachable;
        const artifact_base = std.fs.path.basename(artifact_dir);
        var dir = try path_mod.openExistingDir(artifact_parent);
        defer dir.close(io);
        try dir.deleteTree(io, artifact_base);
    }

    const key_path = try std.fs.path.join(test_env.ctx.allocator, &.{ cache_root, "keys", ArtifactKind.source_fetch.asString(), keyHexFilename("gc-stale-key") });
    defer test_env.ctx.allocator.free(key_path);
    try std.Io.Dir.accessAbsolute(io, key_path, .{});

    const result = try gc(test_env.ctx.allocator, &test_env.ctx);
    try std.testing.expectEqual(@as(usize, 1), result.removed_key_records);
    std.Io.Dir.accessAbsolute(io, key_path, .{}) catch |err| {
        try std.testing.expectEqual(error.FileNotFound, err);
        return;
    };
    try std.testing.expect(false);
}

test "build_cache gc removes unreferenced artifacts" {
    var test_env = try test_helpers.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }
    const io = path_mod.currentIo();

    const src_dir = try std.fs.path.join(test_env.ctx.allocator, &.{ test_env.path, "gc-orphan-src" });
    defer test_env.ctx.allocator.free(src_dir);
    {
        var dir = try path_mod.makePathAndOpenDir(src_dir);
        dir.close(io);
    }

    const src_file = try std.fs.path.join(test_env.ctx.allocator, &.{ src_dir, "hello.txt" });
    defer test_env.ctx.allocator.free(src_file);
    var file = try std.Io.Dir.createFileAbsolute(io, src_file, .{});
    defer file.close(io);
    try file.writeStreamingAll(io, "hello");

    var record = try storeDirectoryForKey(test_env.ctx.allocator, &test_env.ctx, .source_fetch, "gc-orphan-key", src_dir, null);
    defer record.deinit();

    const cache_root = try buildCacheRoot(test_env.ctx.allocator, &test_env.ctx);
    defer test_env.ctx.allocator.free(cache_root);
    const key_path = try std.fs.path.join(test_env.ctx.allocator, &.{ cache_root, "keys", ArtifactKind.source_fetch.asString(), keyHexFilename("gc-orphan-key") });
    defer test_env.ctx.allocator.free(key_path);
    try std.Io.Dir.deleteFileAbsolute(io, key_path);

    const artifact_dir = try std.fs.path.join(test_env.ctx.allocator, &.{ cache_root, "artifacts", record.artifact_digest_hex });
    defer test_env.ctx.allocator.free(artifact_dir);
    try std.Io.Dir.accessAbsolute(io, artifact_dir, .{});

    const result = try gc(test_env.ctx.allocator, &test_env.ctx);
    try std.testing.expectEqual(@as(usize, 1), result.removed_artifacts);
    std.Io.Dir.accessAbsolute(io, artifact_dir, .{}) catch |err| {
        try std.testing.expectEqual(error.FileNotFound, err);
        return;
    };
    try std.testing.expect(false);
}

test "build_cache clear removes all cache entries" {
    var test_env = try test_helpers.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }
    const io = path_mod.currentIo();

    const cache_root = try buildCacheRoot(test_env.ctx.allocator, &test_env.ctx);
    defer test_env.ctx.allocator.free(cache_root);
    {
        var dir = try path_mod.makePathAndOpenDir(cache_root);
        dir.close(io);
    }

    const keys_dir = try std.fs.path.join(test_env.ctx.allocator, &.{ cache_root, "keys" });
    defer test_env.ctx.allocator.free(keys_dir);
    {
        var dir = try path_mod.makePathAndOpenDir(keys_dir);
        dir.close(io);
    }

    const stamp_path = try std.fs.path.join(test_env.ctx.allocator, &.{ cache_root, "stamp.txt" });
    defer test_env.ctx.allocator.free(stamp_path);
    {
        var file = try std.Io.Dir.createFileAbsolute(io, stamp_path, .{});
        defer file.close(io);
        try file.writeStreamingAll(io, "ok");
    }

    const removed = try clear(test_env.ctx.allocator, &test_env.ctx);
    try std.testing.expectEqual(@as(usize, 2), removed);

    // The lock file itself is expected to remain - it's cache infrastructure
    // clear() deliberately skips, not cache content.
    var dir = try path_mod.openExistingDir(cache_root);
    defer dir.close(io);
    var iter = dir.iterate();
    const remaining = (try iter.next(io)).?;
    try std.testing.expectEqualStrings(".lock", remaining.name);
    try std.testing.expect((try iter.next(io)) == null);
}

fn sweepCompanions(allocator: std.mem.Allocator, recipe_dir: []const u8, root: []const u8) error{OutOfMemory}!void {
    var base = mere.Context.init(std.testing.allocator, root);
    defer base.deinit();
    var ctx = base;
    ctx.allocator = allocator;

    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(allocator);
    var out_buf: std.Io.Writer.Allocating = .fromArrayList(allocator, &buf);
    defer out_buf.deinit();
    appendRecipeCompanionInputs(&ctx, &out_buf.writer, recipe_dir) catch return error.OutOfMemory;
}

test "appendRecipeCompanionInputs releases its allocations on every failure point" {
    const th = @import("test_helpers.zig");
    var env = try th.createTestEnv();
    defer {
        env.cleanup();
        std.testing.allocator.destroy(env);
    }
    const a = env.ctx.allocator;
    const dir = try std.fs.path.join(a, &.{ env.path, "recipe-dir" });
    defer a.free(dir);
    try path_mod.ensureDirExists(dir);
    for ([_][]const u8{ "recipe.kdl", "patch-one.patch", "patch-two.patch", "config" }) |name| {
        const file = try std.fs.path.join(a, &.{ dir, name });
        defer a.free(file);
        var handle = try std.Io.Dir.createFileAbsolute(path_mod.currentIo(), file, .{});
        try handle.writeStreamingAll(path_mod.currentIo(), name);
        handle.close(path_mod.currentIo());
    }
    try std.testing.checkAllAllocationFailures(std.testing.allocator, sweepCompanions, .{ dir, env.path });
}

test "a damaged cache record is a miss" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }
    const ctx = &test_env.ctx;
    const allocator = ctx.allocator;
    const io = path_mod.currentIo();
    const dest = try std.fs.path.join(allocator, &.{ test_env.path, "restored" });
    defer allocator.free(dest);
    try test_env.tmp.dir.createDirPath(io, "mere/dev/cache/build/keys/package_archive");
    try test_env.tmp.dir.createDirPath(io, "mere/dev/cache/build/keys/source_fetch");

    const damaged = [_][]const u8{
        // For another kind of entry.
        "kind \"phase_run\"\nkey \"ab\"\nartifact_digest \"cd\"\nactual_subpath \"x\"\n",
        "",
        // Cut short in the middle of a value.
        "kind \"source_fetch\"\nkey \"ab",
        "kind \"package_archive\"\nkey \"ab\"\n",
    };
    for (damaged) |content| {
        try test_env.tmp.dir.writeFile(io, .{ .sub_path = "mere/dev/cache/build/keys/source_fetch/ab", .data = content });
        try std.testing.expect(try restoreDirectoryForKey(allocator, ctx, .source_fetch, "ab", dest) == null);
        try test_env.tmp.dir.writeFile(io, .{ .sub_path = "mere/dev/cache/build/keys/package_archive/ab", .data = content });
        try std.testing.expect(try restorePackageArchiveForKey(allocator, ctx, "ab", dest, dest) == null);
    }
    try std.testing.expect(ctx.diagnostic_context == null);
}

test "damaged package metadata in the cache is a miss, and storing the package again repairs it" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }
    const ctx = &test_env.ctx;
    const allocator = ctx.allocator;
    const io = path_mod.currentIo();
    try test_env.tmp.dir.createDirPath(io, "staging");
    try test_env.tmp.dir.writeFile(io, .{ .sub_path = "staging/file", .data = "payload" });
    try test_env.tmp.dir.createDirPath(io, "output");
    try test_env.tmp.dir.writeFile(io, .{ .sub_path = "output/demo.pkg.tar.zst", .data = "archive bytes" });
    const staging_dir = try std.fs.path.join(allocator, &.{ test_env.path, "staging" });
    defer allocator.free(staging_dir);
    const output_dir = try std.fs.path.join(allocator, &.{ test_env.path, "output" });
    defer allocator.free(output_dir);
    const archive_path = try std.fs.path.join(allocator, &.{ output_dir, "demo.pkg.tar.zst" });
    defer allocator.free(archive_path);
    const archive_hash = try hash.calculateFileHash(ctx, archive_path);
    defer allocator.free(archive_hash);
    const metadata_path = try std.fs.path.join(allocator, &.{ "mere/dev/cache/build/artifacts", archive_hash, "package-archive.kdl" });
    defer allocator.free(metadata_path);

    const damaged = [_][]const u8{
        "archive \"demo\"\ncontent_hash \"ab\"\narchive_hash \"cd\"\nsignature_hex \"abc\"\n",
        "",
        "archive \"demo\"\ncontent_hash \"ab",
        "archive \"demo\"\ncontent_hash \"ab\"\narchive_hash \"cd\"\nsignature_hex \"zz\"\n",
        "archive \"demo\"\ncontent_hash \"ab\"\nsignature_hex \"ab\"\n",
    };
    for (damaged) |content| {
        var record = try storePackageArchiveForKey(allocator, ctx, "ab", staging_dir, archive_path, "content", archive_hash, "signature");
        record.deinit();
        var restored = (try restorePackageArchiveForKey(allocator, ctx, "ab", staging_dir, output_dir)).?;
        defer restored.deinit();
        try std.testing.expectEqualStrings("signature", restored.signature);

        try test_env.tmp.dir.writeFile(io, .{ .sub_path = metadata_path, .data = content });
        try std.testing.expect(try restorePackageArchiveForKey(allocator, ctx, "ab", staging_dir, output_dir) == null);
    }
    try std.testing.expect(ctx.diagnostic_context == null);
}

test "storing a package again completes a cache entry left half stored" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }
    const ctx = &test_env.ctx;
    const allocator = ctx.allocator;
    const io = path_mod.currentIo();
    try test_env.tmp.dir.createDirPath(io, "staging");
    try test_env.tmp.dir.writeFile(io, .{ .sub_path = "staging/file", .data = "payload" });
    try test_env.tmp.dir.createDirPath(io, "output");
    try test_env.tmp.dir.writeFile(io, .{ .sub_path = "output/demo.pkg.tar.zst", .data = "archive bytes" });
    const staging_dir = try std.fs.path.join(allocator, &.{ test_env.path, "staging" });
    defer allocator.free(staging_dir);
    const output_dir = try std.fs.path.join(allocator, &.{ test_env.path, "output" });
    defer allocator.free(output_dir);
    const archive_path = try std.fs.path.join(allocator, &.{ output_dir, "demo.pkg.tar.zst" });
    defer allocator.free(archive_path);
    const archive_hash = try hash.calculateFileHash(ctx, archive_path);
    defer allocator.free(archive_hash);
    const artifact_dir = try std.fs.path.join(allocator, &.{ "mere/dev/cache/build/artifacts", archive_hash });
    defer allocator.free(artifact_dir);
    const cached_archive = try std.fs.path.join(allocator, &.{ artifact_dir, "archive.pkg.tar.zst" });
    defer allocator.free(cached_archive);
    const cached_staging = try std.fs.path.join(allocator, &.{ artifact_dir, "staging" });
    defer allocator.free(cached_staging);

    for ([_]enum { nothing, archive_missing, archive_cut_short, staging_missing }{ .nothing, .archive_missing, .archive_cut_short, .staging_missing }) |left| {
        try test_env.tmp.dir.createDirPath(io, artifact_dir);
        switch (left) {
            .nothing => {},
            .archive_missing => try test_env.tmp.dir.deleteFile(io, cached_archive),
            .archive_cut_short => try test_env.tmp.dir.writeFile(io, .{ .sub_path = cached_archive, .data = "archive" }),
            .staging_missing => try test_env.tmp.dir.deleteTree(io, cached_staging),
        }
        var record = try storePackageArchiveForKey(allocator, ctx, "ab", staging_dir, archive_path, "content", archive_hash, "signature");
        record.deinit();
        var restored = (try restorePackageArchiveForKey(allocator, ctx, "ab", staging_dir, output_dir)) orelse return error.TestExpectedHit;
        restored.deinit();
    }
}

test "a cache key record cut short at any byte is never used without its subpath" {
    var env = try test_helpers.createTestEnv();
    defer {
        env.cleanup();
        std.testing.allocator.destroy(env);
    }
    const ctx = &env.ctx;
    const io = path_mod.currentIo();
    const sub_path = "mere/dev/cache/build/keys/source_unpack/ab";
    try env.tmp.dir.createDirPath(io, std.fs.path.dirname(sub_path).?);
    const key_path = try std.fs.path.join(ctx.allocator, &.{ env.path, sub_path });
    defer ctx.allocator.free(key_path);

    try writeKeyRecord(ctx, ctx.allocator, key_path, .source_unpack, "ab", "cd", "pkg-\"1\"");
    const written = try env.tmp.dir.readFileAlloc(io, sub_path, ctx.allocator, .limited(4096));
    defer ctx.allocator.free(written);
    // Earlier releases wrote the subpath last, and not atomically.
    const earlier = "kind \"source_unpack\"\nkey \"ab\"\nartifact_digest \"cd\"\nrecorded_at_unix 1767000000\nactual_subpath \"pkg-\"1\"\"\n";
    for ([_][]const u8{ written, earlier }) |whole| {
        for (0..whole.len + 1) |len| {
            try env.tmp.dir.writeFile(io, .{ .sub_path = sub_path, .data = whole[0..len] });
            var record = (try usableKeyRecord(ctx.allocator, ctx, .source_unpack, "ab", key_path)) orelse {
                try std.testing.expect(len < whole.len);
                continue;
            };
            defer record.deinit();
            try std.testing.expectEqualStrings("cd", record.artifact_digest_hex);
            try std.testing.expectEqualStrings("pkg-\"1\"", record.actual_subpath orelse return error.TestExpectedSubpath);
        }
    }

    // Having no subpath is recorded, so it is not taken for a missing one.
    try writeKeyRecord(ctx, ctx.allocator, key_path, .source_unpack, "ab", "cd", null);
    var record = (try usableKeyRecord(ctx.allocator, ctx, .source_unpack, "ab", key_path)) orelse return error.TestExpectedHit;
    defer record.deinit();
    try std.testing.expect(record.actual_subpath == null);
    try std.testing.expect(ctx.diagnostic_context == null);
}

/// A recipe split into two packages, staged below `<env.path>/work`.
const SplitFixture = struct {
    env: *test_helpers.TestEnv,
    parsed: recipe.Recipe,
    work: []u8,

    const metadata_name = "split-stage.kdl";
    const files = [_][]const u8{ "usr/bin/tool", "usr/share/a \"quoted\" name" };

    fn init() !SplitFixture {
        const env = try test_helpers.createTestEnv();
        errdefer {
            env.cleanup();
            std.testing.allocator.destroy(env);
        }
        try env.tmp.dir.createDirPath(path_mod.currentIo(), "work/pkg/one/usr/bin");
        try env.tmp.dir.writeFile(path_mod.currentIo(), .{ .sub_path = "work/pkg/one/usr/bin/tool", .data = "tool" });
        var parsed = try recipe.parse(&env.ctx,
            \\recipe { name "one"; version "1.0"; release 1; }
            \\build { script "true"; }
            \\package "one" { files "usr/bin/*"; }
            \\package "two" { files "usr/share/*"; }
        );
        errdefer parsed.deinit();
        return .{ .env = env, .parsed = parsed, .work = try std.fs.path.join(env.ctx.allocator, &.{ env.path, "work" }) };
    }

    fn deinit(self: *SplitFixture) void {
        self.env.ctx.allocator.free(self.work);
        self.parsed.deinit();
        self.env.cleanup();
        std.testing.allocator.destroy(self.env);
    }

    /// Store both packages, and give the metadata's path below the test root.
    fn store(self: *SplitFixture) ![]const u8 {
        const allocator = self.env.ctx.allocator;
        var staged: [2]split_staging.StagedPackage = undefined;
        var copied: [2][1][]const u8 = .{ .{files[0]}, .{files[1]} };
        for (&staged, 0..) |*package, index| {
            package.* = .{
                .pkg_index = index,
                .staging_dir = try std.fs.path.join(allocator, &.{ self.work, "pkg", self.parsed.packages.items[index].name }),
                .copied_files = &copied[index],
            };
        }
        defer for (staged) |package| allocator.free(package.staging_dir);
        var record = try storeSplitStagingForKey(allocator, &self.env.ctx, "ab", self.work, &staged);
        defer record.deinit();
        return std.fs.path.join(allocator, &.{ "mere/dev/cache/build/artifacts", record.artifact_digest_hex, metadata_name });
    }

    /// Whether restoring gives both packages with their files. Anything but
    /// that or a miss that restores no package fails.
    fn restores(self: *SplitFixture) !bool {
        const allocator = self.env.ctx.allocator;
        var staged: std.ArrayList(split_staging.StagedPackage) = .empty;
        defer {
            split_staging.clearStagedPackages(allocator, &staged);
            staged.deinit(allocator);
        }
        var record = (try restoreSplitStagingForKey(allocator, &self.env.ctx, "ab", self.work, self.parsed.packages.items, &staged)) orelse {
            try std.testing.expectEqual(@as(usize, 0), staged.items.len);
            return false;
        };
        defer record.deinit();
        try std.testing.expectEqual(files.len, staged.items.len);
        for (staged.items, files, [_][]const u8{ "one", "two" }) |package, name, package_name| {
            try std.testing.expectEqualStrings(package_name, self.parsed.packages.items[package.pkg_index].name);
            try std.testing.expectEqualStrings(package_name, std.fs.path.basename(package.staging_dir));
            try std.testing.expectEqual(@as(usize, 1), package.copied_files.len);
            try std.testing.expectEqualStrings(name, package.copied_files[0]);
        }
        return true;
    }
};

test "damaged split-stage metadata is a miss, and storing the packages again repairs it" {
    var fx = try SplitFixture.init();
    defer fx.deinit();
    const ctx = &fx.env.ctx;
    const io = path_mod.currentIo();
    const metadata = try fx.store();
    defer ctx.allocator.free(metadata);
    try std.testing.expect(try fx.restores());

    const whole = try fx.env.tmp.dir.readFileAlloc(io, metadata, ctx.allocator, .limited(4096));
    defer ctx.allocator.free(whole);
    for (0..whole.len) |len| {
        try fx.env.tmp.dir.writeFile(io, .{ .sub_path = metadata, .data = whole[0..len] });
        try std.testing.expect(!try fx.restores());
    }
    for ([_][]const u8{ "package \"three\"\nend\n", "package 0\nend\n", "file \"a\"\nend\n", "package \"one\"\nother\nend\n", "package \"one\"\nend\npackage \"two\"\nend\n" }) |damaged| {
        try fx.env.tmp.dir.writeFile(io, .{ .sub_path = metadata, .data = damaged });
        try std.testing.expect(!try fx.restores());
    }
    try fx.env.tmp.dir.deleteFile(io, metadata);
    try std.testing.expect(!try fx.restores());
    try std.testing.expect(ctx.diagnostic_context == null);

    ctx.allocator.free(try fx.store());
    try std.testing.expect(try fx.restores());
}

/// Take away all permissions on `path`, expect `run` to report that naming
/// `subject`, and give them back.
fn expectDenied(env: *test_helpers.TestEnv, path: []const u8, subject: []const u8, context: anytype, run: anytype) !void {
    const io = path_mod.currentIo();
    const before = try env.tmp.dir.statFile(io, path, .{});
    env.ctx.resetDiagnostics();
    try env.tmp.dir.setFilePermissions(io, path, .fromMode(0), .{});
    const outcome = run(context);
    try env.tmp.dir.setFilePermissions(io, path, before.permissions, .{});
    errdefer std.log.err("with {s} unreadable", .{path});
    try std.testing.expectError(error.PermissionDenied, outcome);
    try mere.errors.expectExplained(&env.ctx, error.PermissionDenied, .{ .subject = subject, .details = "Denied" });
}

test "cached split packages keep their files when the recipe lists its packages in another order" {
    var fx = try SplitFixture.init();
    defer fx.deinit();
    fx.env.ctx.allocator.free(try fx.store());
    std.mem.reverse(recipe.BuildArtifact, fx.parsed.packages.items);
    try std.testing.expect(try fx.restores());
}

test "a cached tree that may not be read is reported, not rebuilt" {
    if (std.os.linux.geteuid() == 0) return error.SkipZigTest;
    var fx = try SplitFixture.init();
    defer fx.deinit();
    const allocator = fx.env.ctx.allocator;
    const metadata = try fx.store();
    defer allocator.free(metadata);

    const keys = "mere/dev/cache/build/keys/split_stage";
    const key = try std.fs.path.join(allocator, &.{ keys, keyHexFilename("ab") });
    defer allocator.free(key);
    const artifact = std.fs.path.dirname(metadata).?;
    const payload = try std.fs.path.join(allocator, &.{ artifact, "payload" });
    defer allocator.free(payload);
    const directory = try std.fs.path.join(allocator, &.{ payload, "one/usr" });
    defer allocator.free(directory);
    const file = try std.fs.path.join(allocator, &.{ directory, "bin/tool" });
    defer allocator.free(file);

    // Restoring replaces the stored tree with a copy that is another artifact,
    // so storing comes first.
    for ([_][]const u8{ keys, artifact }) |private| {
        try expectDenied(fx.env, private, private, &fx, SplitFixture.store);
    }
    for ([_][2][]const u8{
        .{ metadata, metadata },
        .{ key, key },
        .{ keys, key },
        .{ artifact, payload },
        .{ payload, payload },
        .{ directory, directory },
        .{ file, file },
    }) |case| try expectDenied(fx.env, case[0], case[1], &fx, SplitFixture.restores);

    try std.testing.expect(try fx.restores());
}

test "a cached package that may not be read is reported, not rebuilt" {
    if (std.os.linux.geteuid() == 0) return error.SkipZigTest;
    var env = try test_helpers.createTestEnv();
    defer {
        env.cleanup();
        std.testing.allocator.destroy(env);
    }
    const allocator = env.ctx.allocator;
    const io = path_mod.currentIo();
    try env.tmp.dir.createDirPath(io, "staging");
    try env.tmp.dir.writeFile(io, .{ .sub_path = "staging/file", .data = "payload" });
    try env.tmp.dir.createDirPath(io, "output");
    try env.tmp.dir.writeFile(io, .{ .sub_path = "output/demo.pkg.tar.zst", .data = "archive bytes" });

    const Package = struct {
        ctx: *mere.Context,
        staging: []const u8,
        output: []const u8,
        archive: []const u8,
        hash: []const u8,

        fn store(self: *const @This()) !void {
            var record = try storePackageArchiveForKey(self.ctx.allocator, self.ctx, "ab", self.staging, self.archive, "content", self.hash, "signature");
            record.deinit();
        }

        fn restore(self: *const @This()) !void {
            var restored = (try restorePackageArchiveForKey(self.ctx.allocator, self.ctx, "ab", self.staging, self.output)) orelse return error.TestExpectedHit;
            restored.deinit();
        }
    };
    const staging = try std.fs.path.join(allocator, &.{ env.path, "staging" });
    defer allocator.free(staging);
    const output = try std.fs.path.join(allocator, &.{ env.path, "output" });
    defer allocator.free(output);
    const archive = try std.fs.path.join(allocator, &.{ output, "demo.pkg.tar.zst" });
    defer allocator.free(archive);
    const archive_hash = try hash.calculateFileHash(&env.ctx, archive);
    defer allocator.free(archive_hash);
    const package: Package = .{ .ctx = &env.ctx, .staging = staging, .output = output, .archive = archive, .hash = archive_hash };
    try package.store();

    const keys = "mere/dev/cache/build/keys/package_archive";
    const artifact = try std.fs.path.join(allocator, &.{ "mere/dev/cache/build/artifacts", archive_hash });
    defer allocator.free(artifact);
    const cached_archive = try std.fs.path.join(allocator, &.{ artifact, "archive.pkg.tar.zst" });
    defer allocator.free(cached_archive);
    const cached_file = try std.fs.path.join(allocator, &.{ artifact, "staging/file" });
    defer allocator.free(cached_file);
    for ([_][]const u8{ keys, artifact, cached_archive }) |private| {
        try expectDenied(env, private, private, &package, Package.store);
        try expectDenied(env, private, private, &package, Package.restore);
    }
    try expectDenied(env, cached_file, cached_file, &package, Package.restore);
    try package.restore();
}

test "a failed copy names a link in a directory that may be listed but not searched" {
    if (std.os.linux.geteuid() == 0) return error.SkipZigTest;
    var env = try test_helpers.createTestEnv();
    defer {
        env.cleanup();
        std.testing.allocator.destroy(env);
    }
    const ctx = &env.ctx;
    const io = path_mod.currentIo();
    try env.tmp.dir.createDirPath(io, "tree/lib");
    try env.tmp.dir.symLink(io, "liba.so.1", "tree/lib/liba.so", .{});
    const tree = try std.fs.path.join(ctx.allocator, &.{ env.path, "tree" });
    defer ctx.allocator.free(tree);
    // A dangling link is not a reason to fail.
    try expectReadable(ctx.allocator, ctx, tree, .directory);

    try env.tmp.dir.setFilePermissions(io, "tree/lib", .fromMode(0o444), .{});
    const outcome = expectReadable(ctx.allocator, ctx, tree, .directory);
    try env.tmp.dir.setFilePermissions(io, "tree/lib", .fromMode(0o755), .{});
    try std.testing.expectError(error.PermissionDenied, outcome);
    try mere.errors.expectExplained(ctx, error.PermissionDenied, .{ .subject = "tree/lib/liba.so", .details = "Denied" });
}
