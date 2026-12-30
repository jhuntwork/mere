// Profile builder - creates symlink tree projections from packages
//
// This module implements profile realization, system generation construction,
// and named-profile generation publishing.
// specs #15 and #19. A profile is a symlink tree projection of store contents.
//
// Key properties:
// - File-level symlinks (directories are created, not symlinked)
// - Path conflicts are hard errors (no implicit resolution)
// - All symlinks are validated for boundary compliance
// - System profiles use nested layout: /mere/profiles/system/gen-N/
// - Named profiles use the same layout: /mere/profiles/<name>/gen-N/ and
//   current, with root -> current for older releases (§15.3.1)

const std = @import("std");
const repeat = @import("repeat.zig").repeat;
const package_manifest = @import("manifest.zig");
const path_safety = @import("path_safety.zig");
const generation = @import("generation.zig");
const profile_layout = @import("profile_layout.zig");
const projection_index = @import("projection_index.zig");
const meta = @import("meta.zig");
const namespace = @import("namespace.zig");
const package_staging = @import("package_staging.zig");
const path = @import("path.zig");
const Context = @import("mere.zig").Context;
const store = @import("store.zig");
const errors = @import("errors.zig");
const publish = @import("publish.zig");

pub const ROOT_DIRNAME = "root";

/// Profile builder error set
///
/// Standard Errors:
/// - OutOfMemory: Memory allocation failed during profile operations
/// - FileSystem: File/directory operations failed (creating dirs, symlinks, reading store)
/// - PermissionDenied: Insufficient permissions for profile directory or store access
/// - InvalidInput: Invalid profile path, store path, or empty inputs
///
/// Profile-Specific Errors:
/// - PathConflict: Two packages provide the same path with different targets,
///   or one provides a path the other needs to be a directory
/// - StorePathNotFound: Package store path doesn't exist
/// - InvalidStoreLayout: Store path doesn't have valid projection metadata
/// - SymlinkEscapesBoundary: Symlink target escapes allowed boundary
const Std = errors.StandardErrors;
pub const ProfileError = Std.OutOfMemory || Std.FileSystem || Std.PermissionDenied || Std.InvalidInput || error{
    PathConflict,
    StorePathNotFound,
    InvalidStoreLayout,
    SymlinkEscapesBoundary,
};

pub const PathConflict = struct {
    path: []const u8,
    package_a: []const u8,
    package_b: []const u8,
    target_a: []const u8,
    target_b: []const u8,
    /// Set when `package_a` provides `path` as a file or link and `package_b`
    /// needs it to be a directory: the path `package_b` provides below it.
    nested_path: ?[]const u8 = null,

    pub fn format(self: PathConflict, allocator: std.mem.Allocator) ![]const u8 {
        if (self.nested_path) |nested_path| return allocator.print(
            "path conflict: '{s}' provided by '{s}' (-> {s}) must be a directory for '{s}' provided by '{s}' (-> {s})",
            .{ self.path, self.package_a, self.target_a, nested_path, self.package_b, self.target_b },
        );
        return allocator.print(
            "path conflict: '{s}' claimed by both '{s}' (-> {s}) and '{s}' (-> {s})",
            .{ self.path, self.package_a, self.target_a, self.package_b, self.target_b },
        );
    }
};

pub const PathConflictDetector = struct {
    allocator: std.mem.Allocator,
    conflicts: std.array_list.Managed(PathConflict),
    path_owners: std.StringHashMap(PathOwner),

    pub const RecordResult = enum {
        added,
        already_present,
        conflict,
    };

    const PathOwner = struct {
        package: []const u8,
        store_path: []const u8,
    };

    pub fn init(allocator: std.mem.Allocator) PathConflictDetector {
        return .{
            .allocator = allocator,
            .conflicts = std.array_list.Managed(PathConflict).init(allocator),
            .path_owners = std.StringHashMap(PathOwner).init(allocator),
        };
    }

    pub fn deinit(self: *PathConflictDetector) void {
        for (self.conflicts.items) |conflict| {
            self.allocator.free(conflict.path);
            self.allocator.free(conflict.package_a);
            self.allocator.free(conflict.package_b);
            self.allocator.free(conflict.target_a);
            self.allocator.free(conflict.target_b);
            if (conflict.nested_path) |nested_path| self.allocator.free(nested_path);
        }
        self.conflicts.deinit();

        var path_it = self.path_owners.iterator();
        while (path_it.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
        }
        self.path_owners.deinit();
    }

    pub fn recordPath(
        self: *PathConflictDetector,
        profile_path: []const u8,
        store_path: []const u8,
        package_name: []const u8,
    ) Std.OutOfMemory!RecordResult {
        if (self.path_owners.get(profile_path)) |existing| {
            if (std.mem.eql(u8, existing.store_path, store_path)) {
                return .already_present;
            }

            const target_a = std.fs.path.join(self.allocator, &.{ existing.store_path, profile_path }) catch {
                return error.OutOfMemory;
            };
            errdefer self.allocator.free(target_a);
            const target_b = std.fs.path.join(self.allocator, &.{ store_path, profile_path }) catch {
                return error.OutOfMemory;
            };
            errdefer self.allocator.free(target_b);

            try self.addConflict(.{
                .path = try self.allocator.dupe(u8, profile_path),
                .package_a = try self.allocator.dupe(u8, existing.package),
                .package_b = try self.allocator.dupe(u8, package_name),
                .target_a = target_a,
                .target_b = target_b,
            });
            return .conflict;
        }

        const key = self.allocator.dupe(u8, profile_path) catch return error.OutOfMemory;
        errdefer self.allocator.free(key);

        self.path_owners.put(key, .{ .package = package_name, .store_path = store_path }) catch {
            self.allocator.free(key);
            return error.OutOfMemory;
        };

        return .added;
    }

    /// Record that `path_a`, a file or link in one package, is a directory
    /// above `path_b` in another.
    fn recordNestedConflict(
        self: *PathConflictDetector,
        path_a: []const u8,
        package_a: generation.PackageEntry,
        path_b: []const u8,
        package_b: generation.PackageEntry,
    ) Std.OutOfMemory!void {
        const allocator = self.allocator;
        const profile_path = try allocator.dupe(u8, path_a);
        errdefer allocator.free(profile_path);
        const nested_path = try allocator.dupe(u8, path_b);
        errdefer allocator.free(nested_path);
        const name_a = try allocator.dupe(u8, package_a.name);
        errdefer allocator.free(name_a);
        const name_b = try allocator.dupe(u8, package_b.name);
        errdefer allocator.free(name_b);
        const target_a = try std.fs.path.join(allocator, &.{ package_a.store_path, path_a });
        errdefer allocator.free(target_a);
        const target_b = try std.fs.path.join(allocator, &.{ package_b.store_path, path_b });
        errdefer allocator.free(target_b);

        try self.addConflict(.{
            .path = profile_path,
            .package_a = name_a,
            .package_b = name_b,
            .target_a = target_a,
            .target_b = target_b,
            .nested_path = nested_path,
        });
    }

    fn addConflict(self: *PathConflictDetector, conflict: PathConflict) Std.OutOfMemory!void {
        self.conflicts.append(conflict) catch return error.OutOfMemory;
    }

    pub fn hasConflicts(self: *const PathConflictDetector) bool {
        return self.conflicts.items.len > 0;
    }

    pub fn conflictCount(self: *const PathConflictDetector) usize {
        return self.conflicts.items.len;
    }

    pub fn getConflicts(self: *const PathConflictDetector) []const PathConflict {
        return self.conflicts.items;
    }

    pub fn formatAllConflicts(self: *const PathConflictDetector, allocator: std.mem.Allocator) ![]const u8 {
        var result = try std.ArrayList(u8).initCapacity(allocator, 0);
        defer result.deinit(allocator);
        var out_buf: std.Io.Writer.Allocating = .fromArrayList(allocator, &result);
        const out = &out_buf.writer;

        try out.print("{d} path conflict(s) detected:\n", .{self.conflicts.items.len});

        for (self.conflicts.items, 0..) |conflict, i| {
            if (i > 0) {
                try out.writeAll("\n");
            }
            try out.writeAll("  - ");
            const message = try conflict.format(allocator);
            defer allocator.free(message);
            try out.writeAll(message);
        }

        result = out_buf.toArrayList();
        return try result.toOwnedSlice(allocator);
    }
};

pub const ProjectionResult = struct {
    stats: ProjectionStats,
    conflicts: PathConflictDetector,
    realization: generation.RealizationData,

    pub fn deinit(self: *ProjectionResult) void {
        self.conflicts.deinit();
        self.realization.deinit();
    }
};

pub const ProjectionStats = struct {
    total_entries: usize,
    materialized_entries: usize,
    reused_entries: usize,
    duration_ns: u64,
};

fn readPackageProjection(
    allocator: std.mem.Allocator,
    ctx: *Context,
    store_path: []const u8,
) ProfileError!projection_index.Data {
    var store_dir = path.openExistingDir(store_path) catch |err| {
        return ctx.fail(switch (err) {
            error.FileNotFound => ProfileError.StorePathNotFound,
            error.AccessDenied => ProfileError.PermissionDenied,
            else => ProfileError.FileSystem,
        }, store_path, "failed to open store path");
    };
    store_dir.close(path.currentIo());

    return projection_index.readFile(allocator, store_path) catch |err| {
        return ctx.fail(switch (err) {
            projection_index.ProjectionError.OutOfMemory => ProfileError.OutOfMemory,
            projection_index.ProjectionError.PermissionDenied => ProfileError.PermissionDenied,
            projection_index.ProjectionError.InvalidInput => ProfileError.InvalidStoreLayout,
            projection_index.ProjectionError.FileSystem => ProfileError.FileSystem,
        }, store_path, "failed to read projection.v1");
    };
}

fn isSystemProfile(profile_dir: []const u8) bool {
    return std.mem.eql(u8, std.fs.path.basename(profile_dir), "system");
}

pub fn getRootPath(allocator: std.mem.Allocator, profile_dir: []const u8) ProfileError![]const u8 {
    return std.fs.path.join(allocator, &.{ profile_dir, ROOT_DIRNAME }) catch ProfileError.OutOfMemory;
}

fn ensureRootOwnedPackages(ctx: *Context, packages: []const generation.PackageEntry) ProfileError!void {
    for (packages) |pkg| {
        if (store.isHardened(pkg.store_path)) continue;
        // store.harden records which entry and step failed; keep that
        // diagnostic rather than replacing it with a generic one.
        _ = store.harden(ctx, pkg.store_path) catch |err| {
            return switch (err) {
                error.OutOfMemory => ProfileError.OutOfMemory,
                error.FileSystem => ProfileError.FileSystem,
                error.InvalidInput => ProfileError.InvalidInput,
                else => ProfileError.PermissionDenied,
            };
        };
    }
}

/// Sort packages by name to ensure indices match the canonical manifest order.
/// The manifest encoder sorts packages alphabetically, so all index-bearing
/// structures (realization, conflict detector) must use the same ordering.
fn canonicalizePackages(allocator: std.mem.Allocator, packages: []const generation.PackageEntry) ProfileError![]const generation.PackageEntry {
    const sorted = allocator.dupe(generation.PackageEntry, packages) catch return ProfileError.OutOfMemory;
    std.mem.sort(generation.PackageEntry, sorted, {}, struct {
        fn lessThan(_: void, a: generation.PackageEntry, b: generation.PackageEntry) bool {
            return std.mem.lessThan(u8, a.name, b.name);
        }
    }.lessThan);
    return sorted;
}

fn mapStoreLockError(err: anyerror) ProfileError {
    return switch (err) {
        error.OutOfMemory => ProfileError.OutOfMemory,
        error.PermissionDenied => ProfileError.PermissionDenied,
        else => ProfileError.FileSystem,
    };
}

/// Build and publish a profile projection. The public operation acquires the
/// process-wide store lock; `buildProfileLocked` is used after that lock is
/// already held.
pub fn buildProfile(
    allocator: std.mem.Allocator,
    ctx: *Context,
    profile_root: []const u8,
    store_root: []const u8,
    packages: []const generation.PackageEntry,
) ProfileError!ProjectionResult {
    ctx.acquireStoreLockForMutation() catch |err| return mapStoreLockError(err);
    defer ctx.releaseStoreLock();
    return buildProfileLocked(allocator, ctx, profile_root, store_root, packages);
}

fn buildProfileLocked(
    allocator: std.mem.Allocator,
    ctx: *Context,
    profile_root: []const u8,
    store_root: []const u8,
    packages: []const generation.PackageEntry,
) ProfileError!ProjectionResult {
    if (profile_root.len == 0 or store_root.len == 0) {
        return ProfileError.InvalidInput;
    }

    const sorted_packages = try canonicalizePackages(allocator, packages);
    defer allocator.free(sorted_packages);

    const started_at = std.Io.Clock.Timestamp.now(path.currentIo(), .awake).raw.toNanoseconds();

    var result = try planProfileRealization(allocator, ctx, profile_root, store_root, sorted_packages);
    errdefer result.deinit();

    if (result.conflicts.hasConflicts()) {
        return result;
    }

    const apply_stats = try applyRealization(
        allocator,
        ctx,
        profile_root,
        sorted_packages,
        &result.realization,
        null,
    );
    result.stats.materialized_entries = apply_stats.materialized_entries;
    result.stats.reused_entries = apply_stats.reused_entries;
    result.stats.duration_ns = @intCast(std.Io.Clock.Timestamp.now(path.currentIo(), .awake).raw.toNanoseconds() - started_at);
    return result;
}

/// Work out every entry of a profile from the selected packages alone. The
/// parent generation is deliberately not an input: a mistake in it would be
/// carried into every generation built after it.
fn planProfileRealization(
    allocator: std.mem.Allocator,
    ctx: *Context,
    profile_root: []const u8,
    store_root: []const u8,
    packages: []const generation.PackageEntry,
) ProfileError!ProjectionResult {
    var detector = PathConflictDetector.init(allocator);
    errdefer detector.deinit();
    var realization = generation.RealizationData.init(allocator);
    errdefer realization.deinit();

    for (packages, 0..) |pkg, pkg_index| {
        try addPackageProjectionToRealization(
            allocator,
            ctx,
            profile_root,
            store_root,
            pkg.store_path,
            pkg.name,
            &detector,
            &realization,
            @intCast(pkg_index),
        );
    }

    realization.canonicalize() catch |err| {
        return ctx.fail(switch (err) {
            generation.GenerationError.OutOfMemory => ProfileError.OutOfMemory,
            generation.GenerationError.InvalidManifest => ProfileError.InvalidInput,
            else => ProfileError.FileSystem,
        }, profile_root, "failed to finalize profile realization");
    };
    try detectNestedPaths(allocator, ctx, profile_root, packages, &realization, &detector);

    return .{
        .stats = .{
            .total_entries = realization.entries.items.len,
            .materialized_entries = 0,
            .reused_entries = 0,
            .duration_ns = 0,
        },
        .conflicts = detector,
        .realization = realization,
    };
}

/// Record a conflict for each package that provides, as a file or link, a path
/// another package needs to be a directory. Every planned path becomes a link
/// in the profile, so a planned path above another would send the lower one
/// through that link into the store.
///
/// Each path's ancestors are looked up because sorting does not bring the two
/// together: `usr/lib64-x` sorts between `usr/lib64` and `usr/lib64/libb.so`.
fn detectNestedPaths(
    allocator: std.mem.Allocator,
    ctx: *Context,
    profile_root: []const u8,
    packages: []const generation.PackageEntry,
    realization: *const generation.RealizationData,
    detector: *PathConflictDetector,
) ProfileError!void {
    const entries = realization.entries.items;
    var entry_by_path = std.StringHashMap(usize).init(allocator);
    defer entry_by_path.deinit();
    entry_by_path.ensureTotalCapacity(@intCast(entries.len)) catch {
        return ctx.fail(ProfileError.OutOfMemory, profile_root, "failed to index planned paths");
    };
    for (entries, 0..) |entry, i| entry_by_path.putAssumeCapacity(entry.path, i);

    // One package can have thousands of paths below the same clash; report
    // the first for each package.
    const Clash = struct { upper_entry: usize, lower_owner: u32 };
    var reported = std.AutoHashMap(Clash, void).init(allocator);
    defer reported.deinit();

    for (entries) |lower| {
        var ancestor = std.fs.path.dirname(lower.path);
        while (ancestor) |ancestor_path| : (ancestor = std.fs.path.dirname(ancestor_path)) {
            const upper_entry = entry_by_path.get(ancestor_path) orelse continue;
            const upper = entries[upper_entry];
            const upper_package = packages[upper.owner_package_index];
            // No payload has a path that is both a directory and not one.
            if (upper.owner_package_index == lower.owner_package_index) {
                return ctx.failFmt(
                    ProfileError.InvalidStoreLayout,
                    upper_package.store_path,
                    "planned paths '{s}' and '{s}' cannot both come from this package",
                    .{ upper.path, lower.path },
                );
            }
            const seen = reported.getOrPut(.{
                .upper_entry = upper_entry,
                .lower_owner = lower.owner_package_index,
            }) catch return ctx.fail(ProfileError.OutOfMemory, lower.path, "failed to record a nested path conflict");
            if (seen.found_existing) continue;
            detector.recordNestedConflict(upper.path, upper_package, lower.path, packages[lower.owner_package_index]) catch {
                return ctx.fail(ProfileError.OutOfMemory, lower.path, "failed to record a nested path conflict");
            };
        }
    }
}

/// Add a single package's projection to the in-memory realization plan.
fn addPackageProjectionToRealization(
    allocator: std.mem.Allocator,
    ctx: *Context,
    profile_root: []const u8,
    store_root: []const u8,
    store_path: []const u8,
    pkg_name: []const u8,
    detector: *PathConflictDetector,
    realization: *generation.RealizationData,
    owner_package_index: u32,
) ProfileError!void {
    if (!path_safety.isWithinBoundary(store_path, store_root)) {
        return ctx.fail(ProfileError.InvalidInput, store_path, "store path outside store root");
    }

    var projection = try readPackageProjection(allocator, ctx, store_path);
    defer projection.deinit();

    for (projection.paths.items) |projected_path| {
        try addRealizationEntry(
            allocator,
            ctx,
            profile_root,
            store_root,
            store_path,
            pkg_name,
            projected_path,
            detector,
            realization,
            owner_package_index,
        );
    }
}

fn addRealizationEntry(
    allocator: std.mem.Allocator,
    ctx: *Context,
    profile_root: []const u8,
    store_root: []const u8,
    store_path: []const u8,
    pkg_name: []const u8,
    projected_path: []const u8,
    detector: *PathConflictDetector,
    realization: *generation.RealizationData,
    owner_package_index: u32,
) ProfileError!void {
    const record_result = detector.recordPath(projected_path, store_path, pkg_name) catch {
        return ctx.fail(ProfileError.OutOfMemory, projected_path, "failed to record path for conflict detection");
    };
    switch (record_result) {
        .already_present => return,
        .conflict => return,
        .added => {},
    }

    const profile_path = std.fs.path.join(allocator, &.{ profile_root, projected_path }) catch {
        return ctx.fail(ProfileError.OutOfMemory, profile_root, "failed to construct profile path");
    };
    defer allocator.free(profile_path);

    const store_target = std.fs.path.join(allocator, &.{ store_path, projected_path }) catch {
        return ctx.fail(ProfileError.OutOfMemory, store_path, "failed to construct store target path");
    };
    defer allocator.free(store_target);

    path_safety.validateProfileSymlink(
        allocator,
        profile_path,
        store_target,
        profile_root,
        store_root,
    ) catch {
        return ctx.fail(ProfileError.SymlinkEscapesBoundary, profile_path, "symlink escapes boundary");
    };

    realization.addEntry(projected_path, owner_package_index) catch |err| {
        return ctx.fail(switch (err) {
            generation.GenerationError.OutOfMemory => ProfileError.OutOfMemory,
            generation.GenerationError.InvalidManifest => ProfileError.InvalidInput,
            else => ProfileError.FileSystem,
        }, projected_path, "failed to record generation realization");
    };
}

/// The directories of one tree, opened below its root without following a
/// symlink. Entries arrive sorted, so the last directory is usually the next.
const TreeDirs = struct {
    allocator: std.mem.Allocator,
    root: std.Io.Dir,
    create_missing: bool,
    last: ?std.Io.Dir = null,
    last_path: std.ArrayList(u8) = .empty,

    /// The returned handle is owned by this value and valid until the next call.
    fn open(self: *TreeDirs, rel_path: []const u8) !std.Io.Dir {
        if (self.last) |last| {
            if (std.mem.eql(u8, self.last_path.items, rel_path)) return last;
            last.close(path.currentIo());
            self.last = null;
        }
        self.last_path.clearRetainingCapacity();
        try self.last_path.appendSlice(self.allocator, rel_path);
        self.last = try path.openDirBeneath(self.root, rel_path, self.create_missing);
        return self.last.?;
    }

    fn deinit(self: *TreeDirs) void {
        if (self.last) |last| last.close(path.currentIo());
        self.last_path.deinit(self.allocator);
        self.root.close(path.currentIo());
    }
};

/// Create the planned links below `profile_root`. Nothing is written through a
/// symlink below that root, whatever the plan says: a projected link leads
/// into the store, so following one would change a store object.
///
/// With `parent_path`, an entry the generation there already has with the same
/// target is hard-linked rather than created, which is faster and shares its
/// disk space. That never changes the result.
fn applyRealization(
    allocator: std.mem.Allocator,
    ctx: *Context,
    profile_root: []const u8,
    packages: []const generation.PackageEntry,
    realization: *const generation.RealizationData,
    parent_path: ?[]const u8,
) ProfileError!ProjectionStats {
    var stats = ProjectionStats{
        .total_entries = realization.entries.items.len,
        .materialized_entries = 0,
        .reused_entries = 0,
        .duration_ns = 0,
    };
    if (realization.entries.items.len == 0) return stats;

    var dirs = TreeDirs{
        .allocator = allocator,
        .root = path.makePathAndOpenDir(profile_root) catch |err| {
            return ctx.failFmt(mapDirError(err), profile_root, "failed to open profile root: {s}", .{@errorName(err)});
        },
        .create_missing = true,
    };
    defer dirs.deinit();

    var parent_dirs: ?TreeDirs = if (parent_path) |parent_root| .{
        .allocator = allocator,
        .root = path.openExistingDir(parent_root) catch |err| {
            return ctx.failFmt(mapDirError(err), parent_root, "failed to open parent generation: {s}", .{@errorName(err)});
        },
        .create_missing = false,
    } else null;
    defer if (parent_dirs) |*opened| opened.deinit();

    for (realization.entries.items) |entry| {
        if (entry.owner_package_index >= packages.len) {
            return ctx.fail(ProfileError.InvalidInput, profile_root, "realization owner index out of bounds");
        }
        const pkg = packages[entry.owner_package_index];

        const profile_path = std.fs.path.join(allocator, &.{ profile_root, entry.path }) catch {
            return ctx.fail(ProfileError.OutOfMemory, profile_root, "failed to construct profile path");
        };
        defer allocator.free(profile_path);

        const dir_path = std.fs.path.dirname(entry.path) orelse "";
        const name = std.fs.path.basename(entry.path);
        const dir = dirs.open(dir_path) catch |err| return switch (err) {
            error.NotDir, error.SymLinkLoop => ctx.fail(
                ProfileError.FileSystem,
                profile_path,
                "refusing to write below a symlink or file in the profile",
            ),
            else => ctx.failFmt(mapDirError(err), profile_path, "failed to open parent directory: {s}", .{@errorName(err)}),
        };

        const physical_target = std.fs.path.join(allocator, &.{ pkg.store_path, entry.path }) catch {
            return ctx.fail(ProfileError.OutOfMemory, pkg.store_path, "failed to construct store target path");
        };
        defer allocator.free(physical_target);

        // Profile symlinks must point at the *logical* store path (/mere/store/...),
        // not the physical `--root` staging path ({root}/mere/store/...). The build
        // and shell namespaces bind-mount `{root}/mere` onto `/mere`, and a booted
        // system has the store at `/mere` directly, so a logical target resolves in
        // all three contexts; a physical target only resolves on the host and dangles
        // inside the build namespace. When no --root is in effect (root_path == "/")
        // the logical and physical targets are identical.
        const store_target = store.toLogicalStorePath(allocator, ctx.root_path, physical_target) catch {
            return ctx.fail(ProfileError.OutOfMemory, physical_target, "failed to construct logical store target path");
        };
        defer allocator.free(store_target);

        if (parent_dirs) |*opened| {
            if (try reuseParentEntry(ctx, opened, dir_path, dir, name, store_target, profile_path)) {
                stats.reused_entries += 1;
                continue;
            }
        }

        publish.replaceSymlink(ctx, dir, store_target, name, .{ .guarantee = .atomic }) catch |err| {
            return ctx.failFmt(mapPublicationError(err), profile_path, "failed to replace profile symlink: {s}", .{@errorName(err)});
        };
        stats.materialized_entries += 1;
    }

    return stats;
}

fn mapDirError(err: anyerror) ProfileError {
    return switch (err) {
        error.OutOfMemory => ProfileError.OutOfMemory,
        error.AccessDenied, error.PermissionDenied => ProfileError.PermissionDenied,
        else => ProfileError.FileSystem,
    };
}

/// Hard-link the parent generation's entry into `dir`. Returns false, so that
/// the caller creates the entry, unless the parent has a symlink to exactly
/// `store_target` there, in a real directory rather than through a symlink.
fn reuseParentEntry(
    ctx: *Context,
    parent_dirs: *TreeDirs,
    dir_path: []const u8,
    dir: std.Io.Dir,
    name: []const u8,
    store_target: []const u8,
    profile_path: []const u8,
) ProfileError!bool {
    const io = path.currentIo();
    const source_dir = parent_dirs.open(dir_path) catch |err| switch (err) {
        error.FileNotFound => return false,
        error.NotDir, error.SymLinkLoop => {
            ctx.debug("creating {s} instead of reusing it: its directory in the parent generation: {s}", .{ profile_path, @errorName(err) });
            return false;
        },
        else => return ctx.failFmt(mapDirError(err), profile_path, "failed to open parent generation directory: {s}", .{@errorName(err)}),
    };

    var target_buf: [std.fs.max_path_bytes]u8 = undefined;
    const target_len = source_dir.readLink(io, name, &target_buf) catch |err| switch (err) {
        error.FileNotFound, error.NotLink => return false,
        else => return ctx.failFmt(mapDirError(err), profile_path, "failed to read parent generation entry: {s}", .{@errorName(err)}),
    };
    if (!std.mem.eql(u8, target_buf[0..target_len], store_target)) return false;

    dir.deleteFile(io, name) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return ctx.failFmt(mapDirError(err), profile_path, "failed to remove existing destination before reuse: {s}", .{@errorName(err)}),
    };
    source_dir.hardLink(name, dir, name, io, .{}) catch |err| {
        return ctx.failFmt(mapDirError(err), profile_path, "failed to reuse parent generation entry: {s}", .{@errorName(err)});
    };
    return true;
}

fn mapPublicationError(err: publish.Error) ProfileError {
    return switch (err) {
        error.OutOfMemory => ProfileError.OutOfMemory,
        error.AccessDenied => ProfileError.PermissionDenied,
        error.InvalidInput => ProfileError.InvalidInput,
        else => ProfileError.FileSystem,
    };
}

fn syncStoreRoot(ctx: *Context, store_root: []const u8) ProfileError!void {
    var dir = path.openExistingDir(store_root) catch |err| {
        return ctx.failFmt(ProfileError.FileSystem, store_root, "failed to open store root: {s}", .{@errorName(err)});
    };
    defer dir.close(path.currentIo());
    publish.syncDir(dir) catch |err| {
        return ctx.failFmt(mapPublicationError(err), store_root, "failed to persist store entries before publishing profile: {s}", .{@errorName(err)});
    };
}

const RealizerRunner = struct {
    context: ?*anyopaque = null,
    runFn: *const fn (?*anyopaque, *Context, []const u8, []const u8, *const meta.Realizer) anyerror!void = runRealizerCommand,

    fn run(self: RealizerRunner, ctx: *Context, stage_path: []const u8, provider_store_path: []const u8, realizer: *const meta.Realizer) !void {
        try self.runFn(self.context, ctx, stage_path, provider_store_path, realizer);
    }
};

fn realizerApplies(
    ctx: *Context,
    stage_path: []const u8,
    inputs: []const []const u8,
) ProfileError!bool {
    package_staging.validatePathPatterns(inputs) catch |err| return switch (err) {
        error.OutOfMemory => ProfileError.OutOfMemory,
        else => ProfileError.InvalidInput,
    };
    var root = std.Io.Dir.openDirAbsolute(path.currentIo(), stage_path, .{ .iterate = true }) catch |err| return searchFailure(ctx, stage_path, err);
    defer root.close(path.currentIo());
    var walker = root.walk(ctx.allocator) catch return ProfileError.OutOfMemory;
    defer walker.deinit();
    while (walker.next(path.currentIo()) catch |err| return searchFailure(ctx, stage_path, err)) |entry| {
        if (entry.kind != .file and entry.kind != .sym_link) continue;
        if (package_staging.matchesPathPatterns(entry.path, inputs) catch |err| return switch (err) {
            error.OutOfMemory => ProfileError.OutOfMemory,
            else => ProfileError.InvalidInput,
        }) return true;
    }
    return false;
}

fn searchFailure(ctx: *Context, stage_path: []const u8, err: anyerror) ProfileError {
    return ctx.failFmt(switch (err) {
        error.OutOfMemory => return ProfileError.OutOfMemory,
        error.AccessDenied, error.PermissionDenied => ProfileError.PermissionDenied,
        else => ProfileError.FileSystem,
    }, stage_path, "failed to search the generation for realizer inputs ({s})", .{@errorName(err)});
}

fn runRealizerCommand(
    _: ?*anyopaque,
    ctx: *Context,
    stage_path: []const u8,
    provider_store_path: []const u8,
    realizer: *const meta.Realizer,
) !void {
    const executable = realizer.command.items[0];
    if (executable.len < 2 or executable[0] != '/') {
        return ctx.fail(ProfileError.InvalidInput, realizer.name, "realizer executable must be an absolute generation path");
    }
    const provider_executable = std.fs.path.resolve(ctx.allocator, &.{ provider_store_path, executable[1..] }) catch
        return ctx.fail(ProfileError.OutOfMemory, realizer.name, "failed to resolve provider executable");
    defer ctx.allocator.free(provider_executable);
    if (!path_safety.isWithinBoundary(provider_executable, provider_store_path)) {
        return ctx.fail(ProfileError.InvalidInput, realizer.name, "realizer executable escapes its provider package");
    }
    std.Io.Dir.accessAbsolute(path.currentIo(), provider_executable, .{}) catch |err| {
        return ctx.fail(switch (err) {
            error.AccessDenied => ProfileError.PermissionDenied,
            else => ProfileError.InvalidInput,
        }, realizer.name, "realizer executable is not provided by its declaring package");
    };

    const mere_root = std.fs.path.join(ctx.allocator, &.{ ctx.root(), "mere" }) catch
        return ProfileError.OutOfMemory;
    defer ctx.allocator.free(mere_root);
    const env_values = [_][]const u8{
        "PATH=/usr/bin:/bin",
        "HOME=/tmp",
        "TMPDIR=/tmp",
        "MERE_REALIZATION_ROOT=/work",
    };
    var envp: [env_values.len][*:0]const u8 = undefined;
    var env_count: usize = 0;
    defer {
        for (envp[0..env_count]) |entry| {
            const value = std.mem.span(entry);
            ctx.allocator.free(entry[0 .. value.len + 1]);
        }
    }
    for (env_values, 0..) |value, i| {
        const owned = ctx.allocator.dupeSentinel(u8, value, 0) catch return ProfileError.OutOfMemory;
        envp[i] = owned.ptr;
        env_count += 1;
    }

    const details_before = ctx.getDiagnosticContext().details;
    const exit_code = namespace.forkAndEnterEnv(ctx, .build, .{
        .profile_root = stage_path,
        .workspace = stage_path,
        .cwd = "/work",
        .command = realizer.command.items,
        .env = &envp,
        .mere_root = mere_root,
    }) catch |err| {
        // Keep the operation and cause namespace setup reported, if any.
        if (!namespace.reportedDetails(ctx, details_before)) {
            ctx.setDiagnosticContextFmt(realizer.name, "failed to enter generation realizer environment: {s}", .{@errorName(err)});
        }
        return switch (err) {
            error.OutOfMemory => ProfileError.OutOfMemory,
            error.PermissionDenied, error.UserNamespacesDisabled, error.MountRestricted => ProfileError.PermissionDenied,
            else => ProfileError.FileSystem,
        };
    };
    if (exit_code != 0) {
        return ctx.fail(ProfileError.FileSystem, realizer.name, "generation realizer command failed");
    }
}

fn runGenerationRealizers(
    ctx: *Context,
    stage_path: []const u8,
    packages: []const generation.PackageEntry,
    runner: RealizerRunner,
) ProfileError!void {
    var names = std.StringHashMap(void).init(ctx.allocator);
    defer {
        var it = names.keyIterator();
        while (it.next()) |name| ctx.allocator.free(name.*);
        names.deinit();
    }

    // Load every definition and snapshot applicability before executing any
    // command. Realizer outputs therefore cannot trigger later realizers.
    var package_metadata: std.ArrayList(meta.Data) = .empty;
    defer {
        for (package_metadata.items) |*pkg_meta| pkg_meta.deinit();
        package_metadata.deinit(ctx.allocator);
    }
    for (packages) |pkg| {
        const pkg_meta = meta.readFile(ctx.allocator, pkg.store_path) catch |err| {
            return ctx.fail(switch (err) {
                error.OutOfMemory => ProfileError.OutOfMemory,
                error.PermissionDenied => ProfileError.PermissionDenied,
                error.InvalidInput, error.ParseError => ProfileError.InvalidInput,
                else => ProfileError.FileSystem,
            }, pkg.store_path, "failed to read generation realizer metadata");
        };
        package_metadata.append(ctx.allocator, pkg_meta) catch {
            var owned = pkg_meta;
            owned.deinit();
            return ProfileError.OutOfMemory;
        };
    }

    const ActiveRealizer = struct {
        package_index: usize,
        realizer_index: usize,
    };
    var active: std.ArrayList(ActiveRealizer) = .empty;
    defer active.deinit(ctx.allocator);

    for (package_metadata.items, 0..) |*pkg_meta, package_index| {
        for (pkg_meta.realizers.items, 0..) |*realizer, realizer_index| {
            if (realizer.name.len == 0 or realizer.command.items.len == 0 or
                realizer.command.items[0].len < 2 or realizer.command.items[0][0] != '/')
            {
                return ctx.fail(ProfileError.InvalidInput, packages[package_index].store_path, "invalid generation realizer metadata");
            }
            package_staging.validatePathPatterns(realizer.inputs.items) catch |err| {
                return ctx.fail(switch (err) {
                    error.OutOfMemory => ProfileError.OutOfMemory,
                    else => ProfileError.InvalidInput,
                }, realizer.name, "invalid generation realizer input patterns");
            };

            const name = ctx.allocator.dupe(u8, realizer.name) catch return ProfileError.OutOfMemory;
            const entry = names.getOrPut(name) catch {
                ctx.allocator.free(name);
                return ProfileError.OutOfMemory;
            };
            if (entry.found_existing) {
                ctx.allocator.free(name);
                return ctx.fail(ProfileError.InvalidInput, realizer.name, "duplicate active generation realizer name");
            }
            if (try realizerApplies(ctx, stage_path, realizer.inputs.items)) {
                active.append(ctx.allocator, .{
                    .package_index = package_index,
                    .realizer_index = realizer_index,
                }) catch return ProfileError.OutOfMemory;
            }
        }
    }

    for (active.items) |selected| {
        const realizer = &package_metadata.items[selected.package_index].realizers.items[selected.realizer_index];
        runner.run(ctx, stage_path, packages[selected.package_index].store_path, realizer) catch |err| {
            return switch (err) {
                error.OutOfMemory => ProfileError.OutOfMemory,
                error.PermissionDenied => ProfileError.PermissionDenied,
                error.InvalidInput => ProfileError.InvalidInput,
                else => ctx.fail(ProfileError.FileSystem, realizer.name, "generation realizer failed"),
            };
        };
    }
}

fn buildProfileManifest(
    allocator: std.mem.Allocator,
    packages: []const generation.PackageEntry,
    generation_num: ?u32,
    parent_generation: ?u32,
    selected_profile: []const u8,
) ProfileError!generation.GenerationManifest {
    var manifest = if (generation_num) |gen_num|
        generation.GenerationManifest.init(allocator, gen_num)
    else
        generation.GenerationManifest.initRoot(allocator);
    errdefer manifest.deinit();

    manifest.parent_generation = parent_generation;
    manifest.selected_profile = allocator.dupe(u8, selected_profile) catch return ProfileError.OutOfMemory;

    for (packages) |pkg| {
        manifest.addPackageWithIntent(
            pkg.name,
            pkg.version,
            pkg.release,
            pkg.arch,
            pkg.store_path,
            pkg.content_hash,
            pkg.requested,
            pkg.constraint_expr,
        ) catch return ProfileError.OutOfMemory;
    }

    return manifest;
}

/// Publish a new generation of a named profile and make it current, under
/// the process-wide store lock (§15.3.1, §15.11). The profile is first
/// brought to the generational layout: an older release's change awaiting
/// adoption is adopted, and a single-root profile is converted. When an
/// adoption moved `current`, the packages the caller computed came from the
/// state before it, so nothing is published and the caller is asked to
/// retry. Returns the new generation's number.
pub fn publishNamedGeneration(
    ctx: *Context,
    profile_dir: []const u8,
    store_root: []const u8,
    packages: []const generation.PackageEntry,
) ProfileError!u32 {
    ctx.acquireStoreLockForMutation() catch |err| return mapStoreLockError(err);
    defer ctx.releaseStoreLock();

    if (isSystemProfile(profile_dir)) {
        return ctx.fail(ProfileError.InvalidInput, profile_dir, "system profile is activated, not published");
    }

    const prepared = profile_layout.prepareForChange(ctx, store_root, profile_dir) catch |err| return switch (err) {
        error.OutOfMemory => ProfileError.OutOfMemory,
        error.PermissionDenied => ProfileError.PermissionDenied,
        error.InvalidInput => ProfileError.InvalidInput,
        error.FileSystem => ProfileError.FileSystem,
    };
    if (prepared.adopted) {
        return ctx.fail(ProfileError.FileSystem, profile_dir, "adopted a change an older release made to this profile; retry the operation");
    }

    const gen_num = try createGenerationLocked(ctx, profile_dir, store_root, packages, prepared.current);

    const io = path.currentIo();
    var dir = std.Io.Dir.openDirAbsolute(io, profile_dir, .{ .follow_symlinks = false }) catch |err| {
        discardGeneration(ctx, profile_dir, gen_num);
        return ctx.fail(switch (err) {
            error.AccessDenied, error.PermissionDenied => ProfileError.PermissionDenied,
            else => ProfileError.FileSystem,
        }, profile_dir, "failed to open profile directory");
    };
    defer dir.close(io);

    profile_layout.publishCurrent(ctx, dir, profile_dir, gen_num) catch |err| {
        // `current` may already name the generation, visible but not
        // durable: then it is published and must stay.
        if (!profile_layout.currentMayName(dir, gen_num)) discardGeneration(ctx, profile_dir, gen_num);
        return switch (err) {
            error.OutOfMemory => ProfileError.OutOfMemory,
            error.PermissionDenied => ProfileError.PermissionDenied,
            error.InvalidInput => ProfileError.InvalidInput,
            error.FileSystem => ProfileError.FileSystem,
        };
    };
    // A first generation gets the compatibility link here; a failure to
    // make it leaves a published generation the next change links.
    ctx.ignore(profile_layout.ensureCompatLink(ctx, dir, profile_dir), "creating the root compatibility link after publishing");
    ctx.resetDiagnostics();
    return gen_num;
}

/// Remove a generation that was built but never made current. A failure is
/// logged: the generation then sits above `current`, which still selects
/// the active realization, or, on a first publish with no `current`, is the
/// only generation and reads as active (§15.3.1 rule 4) although the
/// command reported a failure.
fn discardGeneration(ctx: *Context, profile_dir: []const u8, gen_num: u32) void {
    const gen_path = generation.getGenerationPath(ctx.allocator, profile_dir, gen_num) catch |err| {
        ctx.debug("kept unpublished generation {d}: {s}", .{ gen_num, @errorName(err) });
        return;
    };
    defer ctx.allocator.free(gen_path);
    ctx.ignore(path.deleteTreeAbsolute(gen_path), "removing an unpublished generation");
}

/// Create a generation under the process-wide store lock.
pub fn createGeneration(
    ctx: *Context,
    profile_dir: []const u8,
    store_root: []const u8,
    packages: []const generation.PackageEntry,
    parent_generation: ?u32,
) ProfileError!u32 {
    ctx.acquireStoreLockForMutation() catch |err| return mapStoreLockError(err);
    defer ctx.releaseStoreLock();
    return createGenerationLocked(ctx, profile_dir, store_root, packages, parent_generation);
}

fn createGenerationLocked(
    ctx: *Context,
    profile_dir: []const u8,
    store_root: []const u8,
    packages: []const generation.PackageEntry,
    parent_generation: ?u32,
) ProfileError!u32 {
    return createGenerationWithRealizerRunner(ctx, profile_dir, store_root, packages, parent_generation, .{});
}

fn createGenerationWithRealizerRunner(
    ctx: *Context,
    profile_dir: []const u8,
    store_root: []const u8,
    packages: []const generation.PackageEntry,
    parent_generation: ?u32,
    realizer_runner: RealizerRunner,
) ProfileError!u32 {
    const sorted_packages = try canonicalizePackages(ctx.allocator, packages);
    defer ctx.allocator.free(sorted_packages);

    const started_at = std.Io.Clock.Timestamp.now(path.currentIo(), .awake).raw.toNanoseconds();
    const gen_num = generation.getNextGenerationNumber(profile_dir) catch |err| {
        return ctx.fail(switch (err) {
            generation.GenerationError.ProfilesNotFound => ProfileError.FileSystem,
            generation.GenerationError.PermissionDenied => ProfileError.PermissionDenied,
            generation.GenerationError.OutOfMemory => ProfileError.OutOfMemory,
            else => ProfileError.FileSystem,
        }, profile_dir, "failed to scan profile directory for generations");
    };

    const gen_path = generation.getGenerationPath(ctx.allocator, profile_dir, gen_num) catch {
        return ProfileError.OutOfMemory;
    };
    defer ctx.allocator.free(gen_path);

    // Build outside the visible gen-N namespace. The final rename is the
    // publication point; an interrupted realization can leave only a staging
    // directory, never a generation that activation may select.
    const stage_path = ctx.allocator.print("{s}.staging", .{gen_path}) catch {
        return ProfileError.OutOfMemory;
    };
    defer ctx.allocator.free(stage_path);
    path.deleteTreeAbsolute(stage_path) catch |err| {
        if (err != error.FileNotFound) {
            return ctx.fail(ProfileError.FileSystem, stage_path, "failed to remove stale generation staging directory");
        }
    };
    path.ensureDirExists(stage_path) catch |err| {
        return ctx.fail(switch (err) {
            error.AccessDenied => ProfileError.PermissionDenied,
            else => ProfileError.FileSystem,
        }, stage_path, "failed to create generation staging directory");
    };
    errdefer ctx.ignore(path.deleteTreeAbsolute(stage_path), "removing a generation stage that failed");

    if (isSystemProfile(profile_dir)) {
        try ensureRootOwnedPackages(ctx, sorted_packages);
    }

    const parent_path = if (parent_generation) |parent_num|
        generation.getGenerationPath(ctx.allocator, profile_dir, parent_num) catch {
            return ctx.fail(ProfileError.OutOfMemory, profile_dir, "failed to construct parent generation path");
        }
    else
        null;
    defer if (parent_path) |owned| ctx.allocator.free(owned);

    var result = try planProfileRealization(
        ctx.allocator,
        ctx,
        stage_path,
        store_root,
        sorted_packages,
    );
    defer result.deinit();

    if (result.conflicts.hasConflicts()) {
        const details = result.conflicts.formatAllConflicts(ctx.allocator) catch
            return ctx.fail(ProfileError.PathConflict, profile_dir, "path conflicts detected (details unavailable: out of memory)");
        defer ctx.allocator.free(details);
        return ctx.fail(ProfileError.PathConflict, profile_dir, details);
    }

    const apply_stats = try applyRealization(
        ctx.allocator,
        ctx,
        stage_path,
        sorted_packages,
        &result.realization,
        parent_path,
    );
    result.stats.materialized_entries = apply_stats.materialized_entries;
    result.stats.reused_entries = apply_stats.reused_entries;
    result.stats.duration_ns = @intCast(std.Io.Clock.Timestamp.now(path.currentIo(), .awake).raw.toNanoseconds() - started_at);

    try runGenerationRealizers(ctx, stage_path, sorted_packages, realizer_runner);

    var manifest = try buildProfileManifest(
        ctx.allocator,
        sorted_packages,
        gen_num,
        parent_generation,
        std.fs.path.basename(profile_dir),
    );
    defer manifest.deinit();

    generation.writeRealization(ctx, stage_path, &result.realization) catch |err| {
        return ctx.fail(switch (err) {
            generation.GenerationError.PermissionDenied => ProfileError.PermissionDenied,
            generation.GenerationError.OutOfMemory => ProfileError.OutOfMemory,
            generation.GenerationError.InvalidManifest => ProfileError.InvalidInput,
            else => ProfileError.FileSystem,
        }, stage_path, "failed to write generation realization");
    };

    generation.writeManifest(ctx, stage_path, &manifest) catch |err| {
        return ctx.fail(switch (err) {
            generation.GenerationError.PermissionDenied => ProfileError.PermissionDenied,
            generation.GenerationError.OutOfMemory => ProfileError.OutOfMemory,
            else => ProfileError.FileSystem,
        }, stage_path, "failed to write generation manifest");
    };

    try syncStoreRoot(ctx, store_root);
    const outcome = publish.publishDirectory(ctx, stage_path, gen_path, .{ .mode = .no_replace }) catch |err| {
        return ctx.failFmt(mapPublicationError(err), gen_path, "failed to publish completed generation: {s}", .{@errorName(err)});
    };
    if (outcome == .exists) {
        return ctx.fail(ProfileError.FileSystem, gen_path, "generation appeared during publication");
    }

    ctx.debug(
        "generation {d} built: entries={d} materialized={d} reused={d} duration_ms={d}",
        .{
            gen_num,
            result.stats.total_entries,
            result.stats.materialized_entries,
            result.stats.reused_entries,
            @divFloor(result.stats.duration_ns, std.time.ns_per_ms),
        },
    );

    return gen_num;
}

/// Create a named profile under the process-wide store lock.
pub fn createProfile(
    ctx: *Context,
    profiles_dir: []const u8,
    profile_name: []const u8,
) ProfileError![]const u8 {
    ctx.acquireStoreLockForMutation() catch |err| return mapStoreLockError(err);
    defer ctx.releaseStoreLock();
    return createProfileLocked(ctx, profiles_dir, profile_name);
}

fn createProfileLocked(
    ctx: *Context,
    profiles_dir: []const u8,
    profile_name: []const u8,
) ProfileError![]const u8 {
    const profile_dir = generation.getProfilePath(ctx.allocator, profiles_dir, profile_name) catch {
        return ProfileError.OutOfMemory;
    };
    errdefer ctx.allocator.free(profile_dir);

    path.ensureDirExists(profile_dir) catch |err| {
        return ctx.fail(switch (err) {
            error.AccessDenied => ProfileError.PermissionDenied,
            else => ProfileError.FileSystem,
        }, profile_dir, "failed to create profile directory");
    };

    return profile_dir;
}

const test_content_hash = "abc1230000000000000000000000000000000000000000000000000000000000";
const test_content_hash_b = "def4560000000000000000000000000000000000000000000000000000000000";

fn testPackageEntry(name: []const u8, store_path: []const u8) generation.PackageEntry {
    return .{
        .name = name,
        .version = "1.0",
        .release = 1,
        .arch = "x86_64",
        .store_path = store_path,
        .content_hash = test_content_hash,
    };
}

fn writeProjectionForTestPackage(allocator: std.mem.Allocator, store_path: []const u8) !void {
    var ctx = Context.init(allocator, "/");
    defer ctx.deinit();
    var projection = try projection_index.deriveFromPayload(&ctx, store_path);
    defer projection.deinit();
    try projection_index.writeFile(&ctx, store_path, &projection);
}

/// A payload entry for `writeTestPackage`: a regular file, or a symlink when
/// `link` is set.
const TestEntry = struct {
    path: []const u8,
    link: ?[]const u8 = null,
};

/// Write a package with `entries` and its projection under `store_root`, in
/// the directory a manifest recording `content_hash` resolves to. The caller
/// frees the returned entry's `store_path`.
fn writeTestPackage(
    allocator: std.mem.Allocator,
    store_root: []const u8,
    name: []const u8,
    content_hash: []const u8,
    entries: []const TestEntry,
) !generation.PackageEntry {
    const store_path = try allocator.print("{s}/{s}-{s}-1.0", .{ store_root, content_hash, name });
    errdefer allocator.free(store_path);
    for (entries) |entry| {
        const entry_path = try std.fs.path.join(allocator, &.{ store_path, entry.path });
        defer allocator.free(entry_path);
        try path.ensureParent(entry_path);
        if (entry.link) |target| {
            var parent = try publish.openParent(entry_path);
            defer parent.close();
            try parent.dir.symLink(path.currentIo(), target, parent.name, .{});
        } else {
            var file = try std.Io.Dir.createFileAbsolute(path.currentIo(), entry_path, .{});
            defer file.close(path.currentIo());
            try file.writeStreamingAll(path.currentIo(), name);
        }
    }
    try writeProjectionForTestPackage(allocator, store_path);

    var package = testPackageEntry(name, store_path);
    package.content_hash = content_hash;
    return package;
}

/// Check that a package's payload still has exactly the paths its projection
/// was derived from.
fn expectPayloadUnchanged(allocator: std.mem.Allocator, package: generation.PackageEntry) !void {
    var ctx = Context.init(allocator, "/");
    defer ctx.deinit();
    var recorded = try projection_index.readFile(allocator, package.store_path);
    defer recorded.deinit();
    try projection_index.validateAgainstPayload(&ctx, package.store_path, &recorded);
}

// Tests

test "buildProfile reports a path one package needs as another's directory" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }
    const allocator = test_env.ctx.allocator;
    // Outside `<root>/mere/store` a link target stays a physical path, so the
    // projected links resolve into this test's own store.
    const store_root = try std.fs.path.join(allocator, &.{ test_env.path, "store" });
    defer allocator.free(store_root);

    const cases = [_]struct {
        // The first package in name order is materialized first on a tie, so
        // try the owner of the clashing path on both sides.
        owner: []const u8,
        nested: []const u8,
        link: ?[]const u8,
    }{
        .{ .owner = "aaa", .nested = "bbb", .link = "lib" },
        .{ .owner = "bbb", .nested = "aaa", .link = "lib" },
        .{ .owner = "aaa", .nested = "bbb", .link = "missing" },
        .{ .owner = "aaa", .nested = "bbb", .link = null },
        .{ .owner = "bbb", .nested = "aaa", .link = null },
    };
    for (cases, 0..) |case, i| {
        const case_store = try allocator.print("{s}/{d}", .{ store_root, i });
        defer allocator.free(case_store);
        // `usr/lib64-x` sorts between `usr/lib64` and `usr/lib64/libb.so`.
        const owner = try writeTestPackage(allocator, case_store, case.owner, test_content_hash, &.{
            .{ .path = "usr/lib/liba.so" },
            .{ .path = "usr/lib64", .link = case.link },
            .{ .path = "usr/lib64-x" },
        });
        defer allocator.free(owner.store_path);
        const nested = try writeTestPackage(allocator, case_store, case.nested, test_content_hash_b, &.{
            .{ .path = "usr/lib64/libb.so" },
            .{ .path = "usr/lib64/libc.so" },
        });
        defer allocator.free(nested.store_path);

        const profile_root = try allocator.print("{s}/profiles/{d}", .{ test_env.path, i });
        defer allocator.free(profile_root);
        try path.ensureDirExists(profile_root);

        var result = try buildProfile(allocator, &test_env.ctx, profile_root, case_store, &.{ owner, nested });
        defer result.deinit();
        // One conflict for the pair, however many paths are below the clash.
        try std.testing.expectEqual(@as(usize, 1), result.conflicts.conflictCount());
        const message = try result.conflicts.formatAllConflicts(allocator);
        defer allocator.free(message);
        for ([_][]const u8{ "'aaa'", "'bbb'", "'usr/lib64'", "'usr/lib64/libb.so'" }) |expected| {
            try std.testing.expect(std.mem.indexOf(u8, message, expected) != null);
        }

        const profile_usr = try std.fs.path.join(allocator, &.{ profile_root, "usr" });
        defer allocator.free(profile_usr);
        try std.testing.expect(!path.fileExists(profile_usr));
        try expectPayloadUnchanged(allocator, owner);
        try expectPayloadUnchanged(allocator, nested);
    }
}

test "createGeneration reports a nested path clash with a package kept from the parent" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }
    const allocator = test_env.ctx.allocator;
    const store_root = try std.fs.path.join(allocator, &.{ test_env.path, "mere", "store" });
    defer allocator.free(store_root);

    const owner = try writeTestPackage(allocator, store_root, "aaa", test_content_hash, &.{
        .{ .path = "usr/lib/liba.so" },
        .{ .path = "usr/lib64", .link = "lib" },
    });
    defer allocator.free(owner.store_path);
    const nested = try writeTestPackage(allocator, store_root, "bbb", test_content_hash_b, &.{
        .{ .path = "usr/lib64/libb.so" },
    });
    defer allocator.free(nested.store_path);

    for ([_]generation.PackageEntry{ owner, nested }, [_][]const u8{ "owner", "nested" }) |kept, profile_name| {
        const profile_dir = try std.fs.path.join(allocator, &.{ test_env.path, "profiles", profile_name });
        defer allocator.free(profile_dir);
        try path.ensureDirExists(profile_dir);

        const parent = try createGeneration(&test_env.ctx, profile_dir, store_root, &.{kept}, null);
        try std.testing.expectError(
            ProfileError.PathConflict,
            createGeneration(&test_env.ctx, profile_dir, store_root, &.{ owner, nested }, parent),
        );
        try errors.expectExplained(&test_env.ctx, ProfileError.PathConflict, .{});
        test_env.ctx.resetDiagnostics();
        const refused = try generation.getGenerationPath(allocator, profile_dir, parent + 1);
        defer allocator.free(refused);
        try std.testing.expect(!path.fileExists(refused));
    }
}

test "applying a realization never writes through a link below the profile root" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }
    const allocator = test_env.ctx.allocator;
    const store_root = try std.fs.path.join(allocator, &.{ test_env.path, "store" });
    defer allocator.free(store_root);

    const owner = try writeTestPackage(allocator, store_root, "aaa", test_content_hash, &.{
        .{ .path = "usr/lib/libx.so" },
        .{ .path = "usr/lib64", .link = "lib" },
    });
    defer allocator.free(owner.store_path);
    const nested = try writeTestPackage(allocator, store_root, "bbb", test_content_hash_b, &.{
        .{ .path = "usr/lib64/libx.so" },
    });
    defer allocator.free(nested.store_path);
    const packages = [_]generation.PackageEntry{ owner, nested };

    // A plan the planner would refuse: the first entry makes the second's
    // parent a link into the store.
    {
        var plan = generation.RealizationData.init(allocator);
        defer plan.deinit();
        try plan.addEntry("usr/lib64", 0);
        try plan.addEntry("usr/lib64/libx.so", 1);
        const profile_root = try std.fs.path.join(allocator, &.{ test_env.path, "profiles", "plan" });
        defer allocator.free(profile_root);
        try path.ensureDirExists(profile_root);

        try std.testing.expectError(
            ProfileError.FileSystem,
            applyRealization(allocator, &test_env.ctx, profile_root, &packages, &plan, null),
        );
        try errors.expectExplained(&test_env.ctx, ProfileError.FileSystem, .{});
        test_env.ctx.resetDiagnostics();

        // The write would have replaced the library itself with a link.
        const library = try std.fs.path.join(allocator, &.{ owner.store_path, "usr", "lib", "libx.so" });
        defer allocator.free(library);
        const stat = try std.Io.Dir.cwd().statFile(path.currentIo(), library, .{ .follow_symlinks = false });
        try std.testing.expectEqual(std.Io.File.Kind.file, stat.kind);
    }

    // A link already in the profile root, leading outside it.
    {
        const outside = try std.fs.path.join(allocator, &.{ test_env.path, "outside" });
        defer allocator.free(outside);
        try path.ensureDirExists(outside);
        const profile_root = try std.fs.path.join(allocator, &.{ test_env.path, "profiles", "link" });
        defer allocator.free(profile_root);
        try path.ensureDirExists(profile_root);
        var root_dir = try path.openExistingDir(profile_root);
        defer root_dir.close(path.currentIo());
        try root_dir.symLink(path.currentIo(), outside, "usr", .{});

        var plan = generation.RealizationData.init(allocator);
        defer plan.deinit();
        try plan.addEntry("usr/lib64/libx.so", 1);
        try std.testing.expectError(
            ProfileError.FileSystem,
            applyRealization(allocator, &test_env.ctx, profile_root, &packages, &plan, null),
        );
        try errors.expectExplained(&test_env.ctx, ProfileError.FileSystem, .{});

        const escaped = try std.fs.path.join(allocator, &.{ outside, "lib64" });
        defer allocator.free(escaped);
        try std.testing.expect(!path.fileExists(escaped));
    }
}

test "createGeneration does not reuse entries through a link in the parent" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }
    const allocator = test_env.ctx.allocator;
    const io = path.currentIo();
    const store_root = try std.fs.path.join(allocator, &.{ test_env.path, "mere", "store" });
    defer allocator.free(store_root);
    const package = try writeTestPackage(allocator, store_root, "aaa", test_content_hash, &.{
        .{ .path = "bin/tool" },
    });
    defer allocator.free(package.store_path);
    const profile_dir = try std.fs.path.join(allocator, &.{ test_env.path, "profiles", "dev" });
    defer allocator.free(profile_dir);
    try path.ensureDirExists(profile_dir);
    const parent = try createGeneration(&test_env.ctx, profile_dir, store_root, &.{package}, null);

    // Replace the parent's directory with a link to one holding another file.
    const outside = try std.fs.path.join(allocator, &.{ test_env.path, "outside" });
    defer allocator.free(outside);
    try path.ensureDirExists(outside);
    var outside_dir = try path.openExistingDir(outside);
    defer outside_dir.close(io);
    var other = try outside_dir.createFile(io, "tool", .{});
    other.close(io);
    const parent_path = try generation.getGenerationPath(allocator, profile_dir, parent);
    defer allocator.free(parent_path);
    var parent_dir = try path.openExistingDir(parent_path);
    defer parent_dir.close(io);
    try parent_dir.deleteTree(io, "bin");
    try parent_dir.symLink(io, outside, "bin", .{});

    const child = try createGeneration(&test_env.ctx, profile_dir, store_root, &.{package}, parent);
    const child_path = try generation.getGenerationPath(allocator, profile_dir, child);
    defer allocator.free(child_path);
    const child_tool = try std.fs.path.join(allocator, &.{ child_path, "bin", "tool" });
    defer allocator.free(child_tool);
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const len = try std.Io.Dir.readLinkAbsolute(io, child_tool, &buf);
    try std.testing.expectEqualStrings("/mere/store/" ++ test_content_hash ++ "-aaa-1.0/bin/tool", buf[0..len]);
}

// Spec #19: Profile build creates symlink tree projection from store paths
test "buildProfile creates symlinks for package files" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const allocator = test_env.ctx.allocator;

    // Create store structure
    const store_root = try std.fs.path.join(allocator, &.{ test_env.path, "store" });
    defer allocator.free(store_root);

    const pkg_path = try std.fs.path.join(allocator, &.{ store_root, "abc-test-1.0" });
    defer allocator.free(pkg_path);

    const bin_dir = try std.fs.path.join(allocator, &.{ pkg_path, "bin" });
    defer allocator.free(bin_dir);
    try path.ensureDirExists(bin_dir);

    // Create a file in the package
    const file_path = try std.fs.path.join(allocator, &.{ bin_dir, "hello" });
    defer allocator.free(file_path);
    {
        var f = try std.Io.Dir.createFileAbsolute(path.currentIo(), file_path, .{});
        try f.writeStreamingAll(path.currentIo(), "#!/bin/sh\necho hello\n");
        f.close(path.currentIo());
    }

    try writeProjectionForTestPackage(allocator, pkg_path);

    // Create profile directory
    const profile_root = try std.fs.path.join(allocator, &.{ test_env.path, "profiles", "system-1" });
    defer allocator.free(profile_root);
    try path.ensureDirExists(profile_root);

    // Build profile
    var result = try buildProfile(allocator, &test_env.ctx, profile_root, store_root, &.{testPackageEntry("hello", pkg_path)});
    defer result.deinit();

    try std.testing.expect(!result.conflicts.hasConflicts());
    try std.testing.expectEqual(@as(usize, 1), result.stats.total_entries);
    try std.testing.expectEqual(@as(usize, 1), result.stats.materialized_entries);
    try std.testing.expectEqual(@as(usize, 0), result.stats.reused_entries);

    // Verify symlink was created
    const expected_link = try std.fs.path.join(allocator, &.{ profile_root, "bin", "hello" });
    defer allocator.free(expected_link);

    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const target_len = try std.Io.Dir.readLinkAbsolute(path.currentIo(), expected_link, &buf);
    try std.testing.expectEqualStrings(file_path, buf[0..target_len]);
}

// Regression (mere dev build --root): when the store is staged under
// {root}/mere/store, profile symlinks must target the logical /mere/store path,
// not the physical --root path. The build namespace bind-mounts {root}/mere onto
// /mere and does not expose the host --root path (which lives under /home), so a
// physical target dangles there and execve of /bin/sh fails with an empty
// build.log. A logical target resolves in the namespace, in `mere shell`, and on
// a booted system alike.
test "buildProfile emits logical /mere/store symlink targets under --root staging" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const allocator = test_env.ctx.allocator;

    // Store staged under {root}/mere/store, mirroring a --root build.
    const store_root = try std.fs.path.join(allocator, &.{ test_env.path, "mere", "store" });
    defer allocator.free(store_root);

    const pkg_path = try std.fs.path.join(allocator, &.{ store_root, repeat("a", 64) ++ "-busybox-1.37.0" });
    defer allocator.free(pkg_path);

    const bin_dir = try std.fs.path.join(allocator, &.{ pkg_path, "bin" });
    defer allocator.free(bin_dir);
    try path.ensureDirExists(bin_dir);

    const file_path = try std.fs.path.join(allocator, &.{ bin_dir, "sh" });
    defer allocator.free(file_path);
    {
        var f = try std.Io.Dir.createFileAbsolute(path.currentIo(), file_path, .{});
        try f.writeStreamingAll(path.currentIo(), "#!/bin/sh\n");
        f.close(path.currentIo());
    }

    try writeProjectionForTestPackage(allocator, pkg_path);

    const profile_root = try std.fs.path.join(allocator, &.{ test_env.path, "profiles", "build" });
    defer allocator.free(profile_root);
    try path.ensureDirExists(profile_root);

    var result = try buildProfile(allocator, &test_env.ctx, profile_root, store_root, &.{testPackageEntry("busybox", pkg_path)});
    defer result.deinit();
    try std.testing.expect(!result.conflicts.hasConflicts());

    const link = try std.fs.path.join(allocator, &.{ profile_root, "bin", "sh" });
    defer allocator.free(link);
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const target_len = try std.Io.Dir.readLinkAbsolute(path.currentIo(), link, &buf);
    const target = buf[0..target_len];

    // The target is the logical store path and must NOT embed the --root prefix.
    try std.testing.expectEqualStrings("/mere/store/" ++ repeat("a", 64) ++ "-busybox-1.37.0/bin/sh", target);
    try std.testing.expect(std.mem.indexOf(u8, target, test_env.path) == null);
}

// Spec #19: Path conflicts during profile build are hard errors
test "buildProfile detects path conflicts" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const allocator = test_env.ctx.allocator;

    // Create store structure with two packages having conflicting paths
    const store_root = try std.fs.path.join(allocator, &.{ test_env.path, "store" });
    defer allocator.free(store_root);

    const pkg1_path = try std.fs.path.join(allocator, &.{ store_root, "pkg1-1.0" });
    defer allocator.free(pkg1_path);
    const pkg1_bin = try std.fs.path.join(allocator, &.{ pkg1_path, "bin" });
    defer allocator.free(pkg1_bin);
    try path.ensureDirExists(pkg1_bin);

    const pkg2_path = try std.fs.path.join(allocator, &.{ store_root, "pkg2-1.0" });
    defer allocator.free(pkg2_path);
    const pkg2_bin = try std.fs.path.join(allocator, &.{ pkg2_path, "bin" });
    defer allocator.free(pkg2_bin);
    try path.ensureDirExists(pkg2_bin);

    // Both packages provide bin/foo
    const file1 = try std.fs.path.join(allocator, &.{ pkg1_bin, "foo" });
    defer allocator.free(file1);
    {
        var f = try std.Io.Dir.createFileAbsolute(path.currentIo(), file1, .{});
        try f.writeStreamingAll(path.currentIo(), "pkg1");
        f.close(path.currentIo());
    }

    const file2 = try std.fs.path.join(allocator, &.{ pkg2_bin, "foo" });
    defer allocator.free(file2);
    {
        var f = try std.Io.Dir.createFileAbsolute(path.currentIo(), file2, .{});
        try f.writeStreamingAll(path.currentIo(), "pkg2");
        f.close(path.currentIo());
    }

    try writeProjectionForTestPackage(allocator, pkg1_path);
    try writeProjectionForTestPackage(allocator, pkg2_path);

    // Create profile directory
    const profile_root = try std.fs.path.join(allocator, &.{ test_env.path, "profiles", "system-1" });
    defer allocator.free(profile_root);
    try path.ensureDirExists(profile_root);

    // Build profile - should succeed but report conflicts
    var result = try buildProfile(
        allocator,
        &test_env.ctx,
        profile_root,
        store_root,
        &.{ testPackageEntry("pkg1", pkg1_path), testPackageEntry("pkg2", pkg2_path) },
    );
    defer result.deinit();

    // Should have detected a conflict
    try std.testing.expect(result.conflicts.hasConflicts());
    try std.testing.expectEqual(@as(usize, 1), result.conflicts.conflictCount());

    // Verify conflict details
    const conflicts = result.conflicts.getConflicts();
    try std.testing.expect(std.mem.endsWith(u8, conflicts[0].path, "bin/foo"));
}

// Spec #19: package metadata files are excluded from profile projection
test "buildProfile skips package metadata files" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const allocator = test_env.ctx.allocator;

    // Create store structure
    const store_root = try std.fs.path.join(allocator, &.{ test_env.path, "store" });
    defer allocator.free(store_root);

    const pkg_path = try std.fs.path.join(allocator, &.{ store_root, "abc-test-1.0" });
    defer allocator.free(pkg_path);
    try path.ensureDirExists(pkg_path);

    // Create manifest files under .mere/ (should be skipped)
    const manifest_path = try std.fs.path.join(allocator, &.{ pkg_path, package_manifest.MANIFEST_FILENAME });
    defer allocator.free(manifest_path);
    {
        try path.ensureDirExists(std.fs.path.dirname(manifest_path).?);
        var f = try std.Io.Dir.createFileAbsolute(path.currentIo(), manifest_path, .{});
        try f.writeStreamingAll(path.currentIo(), "manifest");
        f.close(path.currentIo());
    }

    const sig_path = try std.fs.path.join(allocator, &.{ pkg_path, package_manifest.MANIFEST_SIG_FILENAME });
    defer allocator.free(sig_path);
    {
        var f = try std.Io.Dir.createFileAbsolute(path.currentIo(), sig_path, .{});
        try f.writeStreamingAll(path.currentIo(), "sig");
        f.close(path.currentIo());
    }

    const meta_path = try std.fs.path.join(allocator, &.{ pkg_path, package_manifest.META_KDL_FILENAME });
    defer allocator.free(meta_path);
    {
        try path.ensureDirExists(std.fs.path.dirname(meta_path).?);
        var f = try std.Io.Dir.createFileAbsolute(path.currentIo(), meta_path, .{});
        try f.writeStreamingAll(path.currentIo(), "metadata");
        f.close(path.currentIo());
    }

    // Create a regular file that should be included
    const bin_path = try std.fs.path.join(allocator, &.{ pkg_path, "bin", "tool" });
    defer allocator.free(bin_path);
    {
        const parent = std.fs.path.dirname(bin_path) orelse pkg_path;
        try path.ensureDirExists(parent);
        var f = try std.Io.Dir.createFileAbsolute(path.currentIo(), bin_path, .{});
        try f.writeStreamingAll(path.currentIo(), "tool");
        f.close(path.currentIo());
    }

    try writeProjectionForTestPackage(allocator, pkg_path);

    // Create profile directory
    const profile_root = try std.fs.path.join(allocator, &.{ test_env.path, "profiles", "system-1" });
    defer allocator.free(profile_root);
    try path.ensureDirExists(profile_root);

    // Build profile
    var result = try buildProfile(allocator, &test_env.ctx, profile_root, store_root, &.{testPackageEntry("test", pkg_path)});
    defer result.deinit();

    // Only the regular file should be included
    try std.testing.expect(!result.conflicts.hasConflicts());
    try std.testing.expectEqual(@as(usize, 1), result.stats.total_entries);
    try std.testing.expectEqual(@as(usize, 1), result.stats.materialized_entries);
    try std.testing.expectEqual(@as(usize, 0), result.stats.reused_entries);

    // Verify .mere metadata was not linked
    const manifest_link = try std.fs.path.join(allocator, &.{ profile_root, package_manifest.MANIFEST_FILENAME });
    defer allocator.free(manifest_link);
    try std.testing.expect(!path.fileExists(manifest_link));

    // Verify .mere was not linked
    const mere_link = try std.fs.path.join(allocator, &.{ profile_root, ".mere" });
    defer allocator.free(mere_link);
    // Check directory doesn't exist
    const maybe_dir = std.Io.Dir.openDirAbsolute(path.currentIo(), mere_link, .{});
    if (maybe_dir) |dir| {
        @constCast(&dir).close(path.currentIo());
        try std.testing.expect(false); // Should not exist
    } else |err| {
        try std.testing.expect(err == error.FileNotFound);
    }
}

test "profile directory publication failures preserve the visibility boundary" {
    const th = @import("test_helpers.zig");
    const faults = @import("fault_injection.zig");
    defer faults.clearForTest();
    var env = try th.createTestEnv();
    defer {
        env.cleanup();
        std.testing.allocator.destroy(env);
    }
    const allocator = env.ctx.allocator;
    const store_root = try std.fs.path.join(allocator, &.{ env.path, "mere", "store" });
    defer allocator.free(store_root);
    try path.ensureDirExists(store_root);
    const profile_dir = try std.fs.path.join(allocator, &.{ env.path, "profiles", "dev" });
    defer allocator.free(profile_dir);
    try path.ensureDirExists(profile_dir);
    const gen_path = try generation.getGenerationPath(allocator, profile_dir, 1);
    defer allocator.free(gen_path);

    faults.setForTest(.publish_directory_before_rename, .fail);
    try std.testing.expectError(ProfileError.FileSystem, createGeneration(&env.ctx, profile_dir, store_root, &.{}, null));
    try errors.expectExplained(&env.ctx, ProfileError.FileSystem, .{});
    try std.testing.expect(!path.fileExists(gen_path));
    faults.setForTest(.publish_directory_after_rename, .fail);
    try std.testing.expectError(ProfileError.FileSystem, createGeneration(&env.ctx, profile_dir, store_root, &.{}, null));
    try errors.expectExplained(&env.ctx, ProfileError.FileSystem, .{});
    var manifest = try generation.readManifest(&env.ctx, store_root, gen_path);
    defer manifest.deinit();
}

const NamedFixture = struct {
    env: *@import("test_helpers.zig").TestEnv,
    store_root: []u8,
    profile_dir: []u8,
    dir: std.Io.Dir,
    link_buf: [std.fs.max_path_bytes]u8 = undefined,

    fn init() !NamedFixture {
        const th = @import("test_helpers.zig");
        const env = try th.createTestEnv();
        errdefer {
            env.cleanup();
            std.testing.allocator.destroy(env);
        }
        const a = env.ctx.allocator;
        const store_root = try std.fs.path.join(a, &.{ env.path, "mere", "store" });
        errdefer a.free(store_root);
        try path.ensureDirExists(store_root);
        const profile_dir = try std.fs.path.join(a, &.{ env.path, "mere", "profiles", "dev" });
        errdefer a.free(profile_dir);
        try path.ensureDirExists(profile_dir);
        const dir = try std.Io.Dir.openDirAbsolute(path.currentIo(), profile_dir, .{});
        return .{ .env = env, .store_root = store_root, .profile_dir = profile_dir, .dir = dir };
    }

    fn deinit(self: *NamedFixture) void {
        const a = self.env.ctx.allocator;
        self.dir.close(path.currentIo());
        a.free(self.store_root);
        a.free(self.profile_dir);
        self.env.cleanup();
        std.testing.allocator.destroy(self.env);
    }

    /// A single-root realization as an older release wrote it: a manifest
    /// without a generation number.
    fn singleRoot(self: *NamedFixture, marker: []const u8) !void {
        const a = self.env.ctx.allocator;
        const root_path = try std.fs.path.join(a, &.{ self.profile_dir, "root" });
        defer a.free(root_path);
        // Build a complete realization, then make it a root: rename it and
        // replace its manifest with one that has no generation number.
        const built = try createGeneration(&self.env.ctx, self.profile_dir, self.store_root, &.{}, null);
        const built_name = try a.print("gen-{d}", .{built});
        defer a.free(built_name);
        try self.dir.rename(built_name, self.dir, "root", path.currentIo());
        var manifest = generation.GenerationManifest.initRoot(a);
        defer manifest.deinit();
        manifest.notes = marker;
        try generation.writeManifest(&self.env.ctx, root_path, &manifest);
        manifest.notes = null;
    }

    fn publish(self: *NamedFixture) ProfileError!u32 {
        return publishNamedGeneration(&self.env.ctx, self.profile_dir, self.store_root, &.{});
    }

    fn link(self: *NamedFixture, name: []const u8) ![]const u8 {
        const len = try self.dir.readLink(path.currentIo(), name, &self.link_buf);
        return self.link_buf[0..len];
    }

    fn notes(self: *NamedFixture, number: u32) !?[]const u8 {
        const a = self.env.ctx.allocator;
        const gen_path = try generation.getGenerationPath(a, self.profile_dir, number);
        defer a.free(gen_path);
        var manifest = try generation.readManifest(&self.env.ctx, self.store_root, gen_path);
        defer manifest.deinit();
        if (manifest.notes) |n| {
            const len = @min(n.len, self.link_buf.len);
            @memcpy(self.link_buf[0..len], n[0..len]);
            return self.link_buf[0..len];
        }
        return null;
    }
};

test "publishNamedGeneration publishes a first generation with current and the root link" {
    var f = try NamedFixture.init();
    defer f.deinit();
    try std.testing.expectEqual(@as(u32, 1), try f.publish());
    try std.testing.expectEqualStrings("gen-1", try f.link("current"));
    try std.testing.expectEqualStrings("current", try f.link("root"));
    try std.testing.expectEqual(@as(u32, 2), try f.publish());
    try std.testing.expectEqualStrings("gen-2", try f.link("current"));
}

test "publishNamedGeneration converts a single-root profile first, keeping its tree as a generation" {
    var f = try NamedFixture.init();
    defer f.deinit();
    try f.singleRoot("old tree");
    try std.testing.expectEqual(@as(u32, 2), try f.publish());
    try std.testing.expectEqualStrings("gen-2", try f.link("current"));
    try std.testing.expectEqualStrings("current", try f.link("root"));
    try std.testing.expectEqualStrings("old tree", (try f.notes(1)).?);
}

test "publishNamedGeneration completes an interrupted conversion" {
    var f = try NamedFixture.init();
    defer f.deinit();
    try f.singleRoot("old tree");
    try f.dir.rename("root", f.dir, "gen-1", path.currentIo());
    try std.testing.expectEqual(@as(u32, 2), try f.publish());
    try std.testing.expectEqualStrings("gen-2", try f.link("current"));
    try std.testing.expectEqualStrings("old tree", (try f.notes(1)).?);
}

test "publishNamedGeneration adopts an older release's root beside current, then asks to retry" {
    var f = try NamedFixture.init();
    defer f.deinit();
    _ = try f.publish();
    // An older release swapped a new root/ in place of the link.
    try f.dir.deleteFile(path.currentIo(), "root");
    try f.singleRoot("older release change");

    try std.testing.expectError(ProfileError.FileSystem, f.publish());
    try std.testing.expectEqualStrings("gen-2", try f.link("current"));
    try std.testing.expectEqualStrings("older release change", (try f.notes(2)).?);
    try std.testing.expectEqualStrings("current", try f.link("root"));
    try std.testing.expectError(error.FileNotFound, f.link(".adopting"));

    f.env.ctx.resetDiagnostics();
    try std.testing.expectEqual(@as(u32, 3), try f.publish());
    try std.testing.expectEqualStrings("gen-3", try f.link("current"));
}

test "publishNamedGeneration finishes an adoption interrupted after the rename" {
    var f = try NamedFixture.init();
    defer f.deinit();
    _ = try f.publish();
    try f.dir.deleteFile(path.currentIo(), "root");
    try f.singleRoot("older release change");
    try f.dir.symLink(path.currentIo(), "gen-2", ".adopting", .{});
    try f.dir.rename("root", f.dir, "gen-2", path.currentIo());

    try std.testing.expectError(ProfileError.FileSystem, f.publish());
    try std.testing.expectEqualStrings("gen-2", try f.link("current"));
    try std.testing.expectError(error.FileNotFound, f.link(".adopting"));
    try std.testing.expectEqualStrings("current", try f.link("root"));
}

test "publishNamedGeneration keeps a generation current already names when the switch is not durable" {
    const faults = @import("fault_injection.zig");
    defer faults.clearForTest();
    var f = try NamedFixture.init();
    defer f.deinit();
    _ = try f.publish();

    // Fails before the rename: the new generation is removed.
    faults.setForTest(.publish_symlink_before_rename, .fail);
    try std.testing.expectError(ProfileError.FileSystem, f.publish());
    try std.testing.expectEqualStrings("gen-1", try f.link("current"));
    try std.testing.expectError(error.FileNotFound, f.dir.statFile(path.currentIo(), "gen-2", .{}));

    // Fails after it: current names the new generation, which stays.
    f.env.ctx.resetDiagnostics();
    faults.setForTest(.publish_symlink_after_rename, .fail);
    try std.testing.expectError(ProfileError.FileSystem, f.publish());
    try std.testing.expectEqualStrings("gen-2", try f.link("current"));
    _ = try f.dir.statFile(path.currentIo(), "gen-2/profile.kdl", .{});
}

test "publishNamedGeneration finishes an adoption interrupted before the rename" {
    var f = try NamedFixture.init();
    defer f.deinit();
    _ = try f.publish();
    try f.dir.deleteFile(path.currentIo(), "root");
    try f.singleRoot("older release change");
    try f.dir.symLink(path.currentIo(), "gen-3", ".adopting", .{});

    try std.testing.expectError(ProfileError.FileSystem, f.publish());
    try std.testing.expectEqualStrings("gen-3", try f.link("current"));
    try std.testing.expectEqualStrings("older release change", (try f.notes(3)).?);
    try std.testing.expectError(error.FileNotFound, f.link(".adopting"));
    try std.testing.expectEqualStrings("current", try f.link("root"));
}

test "publishNamedGeneration completes a first publish interrupted before current" {
    var f = try NamedFixture.init();
    defer f.deinit();
    _ = try createGeneration(&f.env.ctx, f.profile_dir, f.store_root, &.{}, null);
    try std.testing.expectEqual(@as(u32, 2), try f.publish());
    try std.testing.expectEqualStrings("gen-2", try f.link("current"));
    try std.testing.expectEqualStrings("current", try f.link("root"));
}

test "publishNamedGeneration replaces a root that is neither the link nor a directory" {
    var f = try NamedFixture.init();
    defer f.deinit();
    _ = try f.publish();
    try f.dir.deleteFile(path.currentIo(), "root");
    try f.dir.writeFile(path.currentIo(), .{ .sub_path = "root", .data = "stray" });
    _ = try f.publish();
    try std.testing.expectEqualStrings("current", try f.link("root"));

    try f.dir.deleteFile(path.currentIo(), "root");
    try f.dir.symLink(path.currentIo(), "gen-1", "root", .{});
    _ = try f.publish();
    try std.testing.expectEqualStrings("current", try f.link("root"));
}

test "publishNamedGeneration refuses a profile whose adoption record is not a link to a generation" {
    var f = try NamedFixture.init();
    defer f.deinit();
    _ = try f.publish();
    try f.dir.writeFile(path.currentIo(), .{ .sub_path = ".adopting", .data = "" });
    try std.testing.expectError(ProfileError.InvalidInput, f.publish());
    try std.testing.expectEqualStrings("gen-1", try f.link("current"));
}

test "publishNamedGeneration finishes an adoption whose current was already switched" {
    var f = try NamedFixture.init();
    defer f.deinit();
    _ = try f.publish();
    try f.dir.symLink(path.currentIo(), "gen-1", ".adopting", .{});
    // Nothing moved, so no retry is asked for.
    try std.testing.expectEqual(@as(u32, 2), try f.publish());
    try std.testing.expectError(error.FileNotFound, f.link(".adopting"));
}

test "publishNamedGeneration refuses a broken profile" {
    var f = try NamedFixture.init();
    defer f.deinit();
    try f.dir.symLink(path.currentIo(), "elsewhere", "current", .{});
    try std.testing.expectError(ProfileError.InvalidInput, f.publish());
}

test "createGeneration creates full generation" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const allocator = test_env.ctx.allocator;

    // Create store structure
    const store_root = try std.fs.path.join(allocator, &.{ test_env.path, "mere", "store" });
    defer allocator.free(store_root);
    try path.ensureDirExists(store_root);

    const pkg_path = try std.fs.path.join(allocator, &.{ store_root, "abc123def456789012345678901234567890123456789012345678901234-test-1.0" });
    defer allocator.free(pkg_path);

    const bin_dir = try std.fs.path.join(allocator, &.{ pkg_path, "bin" });
    defer allocator.free(bin_dir);
    try path.ensureDirExists(bin_dir);

    const file_path = try std.fs.path.join(allocator, &.{ bin_dir, "test" });
    defer allocator.free(file_path);
    {
        var f = try std.Io.Dir.createFileAbsolute(path.currentIo(), file_path, .{});
        try f.writeStreamingAll(path.currentIo(), "test");
        f.close(path.currentIo());
    }

    try writeProjectionForTestPackage(allocator, pkg_path);

    // Create profile directory (new layout: profiles/<name>/)
    const profile_dir = try std.fs.path.join(allocator, &.{ test_env.path, "profiles", "dev" });
    defer allocator.free(profile_dir);
    try path.ensureDirExists(profile_dir);

    // Create package entry
    const packages = [_]generation.PackageEntry{
        .{
            .name = "test",
            .version = "1.0",
            .release = 1,
            .arch = "x86_64",
            .store_path = pkg_path,
            .content_hash = "abc123def456789012345678901234567890123456789012345678901234",
        },
    };

    // Create generation (now takes profile_dir, not profiles_dir)
    const gen_num = try createGeneration(&test_env.ctx, profile_dir, store_root, &packages, null);

    try std.testing.expectEqual(@as(u32, 1), gen_num);

    // Verify generation directory exists (new layout: profile_dir/gen-N)
    const gen_path = try std.fs.path.join(allocator, &.{ profile_dir, "gen-1" });
    defer allocator.free(gen_path);
    const manifest_path = try std.fs.path.join(allocator, &.{ gen_path, "profile.kdl" });
    defer allocator.free(manifest_path);
    try std.testing.expect(path.fileExists(manifest_path));
    const realization_path = try std.fs.path.join(allocator, &.{ gen_path, generation.REALIZATION_FILENAME });
    defer allocator.free(realization_path);
    try std.testing.expect(path.fileExists(realization_path));

    // Verify symlink was created
    const link_path = try std.fs.path.join(allocator, &.{ gen_path, "bin", "test" });
    defer allocator.free(link_path);
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const target_len = try std.Io.Dir.readLinkAbsolute(path.currentIo(), link_path, &buf);
    // The on-disk symlink target is the logical store path (/mere/store/...),
    // independent of the physical --root staging location. See
    // store.toLogicalStorePath.
    const expected_target = try store.toLogicalStorePath(allocator, test_env.ctx.root_path, file_path);
    defer allocator.free(expected_target);
    try std.testing.expectEqualStrings(expected_target, buf[0..target_len]);

    // Verify manifest was written
    var manifest = try generation.readManifest(&test_env.ctx, store_root, gen_path);
    defer manifest.deinit();
    try std.testing.expectEqual(@as(u32, 1), manifest.generation);
    try std.testing.expectEqual(@as(usize, 1), manifest.packages.items.len);
    try std.testing.expectEqualStrings("test", manifest.packages.items[0].name);

    var realization = try generation.readRealization(allocator, gen_path);
    defer realization.deinit();
    try std.testing.expectEqual(@as(usize, 1), realization.entries.items.len);
    try std.testing.expectEqualStrings("bin/test", realization.entries.items[0].path);
    try std.testing.expectEqual(@as(u32, 0), realization.entries.items[0].owner_package_index);
}

test "createGeneration reuses unchanged entries from parent generation" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const allocator = test_env.ctx.allocator;
    const store_root = try std.fs.path.join(allocator, &.{ test_env.path, "mere", "store" });
    defer allocator.free(store_root);
    try path.ensureDirExists(store_root);
    const pkg_path = try std.fs.path.join(allocator, &.{ store_root, test_content_hash ++ "-test-1.0" });
    defer allocator.free(pkg_path);
    const bin_dir = try std.fs.path.join(allocator, &.{ pkg_path, "bin" });
    defer allocator.free(bin_dir);
    try path.ensureDirExists(bin_dir);

    const file_path = try std.fs.path.join(allocator, &.{ bin_dir, "test" });
    defer allocator.free(file_path);
    {
        var f = try std.Io.Dir.createFileAbsolute(path.currentIo(), file_path, .{});
        defer f.close(path.currentIo());
        try f.writeStreamingAll(path.currentIo(), "test");
    }
    try writeProjectionForTestPackage(allocator, pkg_path);

    const profile_dir = try std.fs.path.join(allocator, &.{ test_env.path, "profiles", "dev" });
    defer allocator.free(profile_dir);
    try path.ensureDirExists(profile_dir);

    const packages = [_]generation.PackageEntry{testPackageEntry("test", pkg_path)};

    const gen1 = try createGeneration(&test_env.ctx, profile_dir, store_root, &packages, null);
    try std.testing.expectEqual(@as(u32, 1), gen1);
    const gen2 = try createGeneration(&test_env.ctx, profile_dir, store_root, &packages, 1);
    try std.testing.expectEqual(@as(u32, 2), gen2);

    const gen1_link = try std.fs.path.join(allocator, &.{ profile_dir, "gen-1", "bin", "test" });
    defer allocator.free(gen1_link);
    const gen2_link = try std.fs.path.join(allocator, &.{ profile_dir, "gen-2", "bin", "test" });
    defer allocator.free(gen2_link);

    const gen1_link_z = try allocator.dupeSentinel(u8, gen1_link, 0);
    defer allocator.free(gen1_link_z);
    const gen2_link_z = try allocator.dupeSentinel(u8, gen2_link, 0);
    defer allocator.free(gen2_link_z);

    var statx1 = std.mem.zeroes(std.os.linux.Statx);
    var statx2 = std.mem.zeroes(std.os.linux.Statx);
    switch (std.os.linux.errno(std.os.linux.statx(std.posix.AT.FDCWD, gen1_link_z, std.posix.AT.SYMLINK_NOFOLLOW, .{
        .INO = true,
    }, &statx1))) {
        .SUCCESS => {},
        else => return error.FileSystem,
    }
    switch (std.os.linux.errno(std.os.linux.statx(std.posix.AT.FDCWD, gen2_link_z, std.posix.AT.SYMLINK_NOFOLLOW, .{
        .INO = true,
    }, &statx2))) {
        .SUCCESS => {},
        else => return error.FileSystem,
    }
    try std.testing.expectEqual(statx1.ino, statx2.ino);
}

test "createGeneration refuses a kept package whose projection.v1 is missing" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }
    const allocator = test_env.ctx.allocator;
    const store_root = try std.fs.path.join(allocator, &.{ test_env.path, "mere", "store" });
    defer allocator.free(store_root);
    const package = try writeTestPackage(allocator, store_root, "aaa", test_content_hash, &.{.{ .path = "bin/tool" }});
    defer allocator.free(package.store_path);
    const profile_dir = try std.fs.path.join(allocator, &.{ test_env.path, "profiles", "dev" });
    defer allocator.free(profile_dir);
    try path.ensureDirExists(profile_dir);
    const parent = try createGeneration(&test_env.ctx, profile_dir, store_root, &.{package}, null);

    const projection_path = try std.fs.path.join(allocator, &.{ package.store_path, package_manifest.PROJECTION_FILENAME });
    defer allocator.free(projection_path);
    try std.Io.Dir.deleteFileAbsolute(path.currentIo(), projection_path);

    try std.testing.expectError(
        ProfileError.InvalidStoreLayout,
        createGeneration(&test_env.ctx, profile_dir, store_root, &.{package}, parent),
    );
    try errors.expectExplained(&test_env.ctx, ProfileError.InvalidStoreLayout, .{});
}

test "createGeneration detects conflicts with a package kept from the parent" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }
    const allocator = test_env.ctx.allocator;
    const store_root = try std.fs.path.join(allocator, &.{ test_env.path, "mere", "store" });
    defer allocator.free(store_root);
    const kept = try writeTestPackage(allocator, store_root, "pkg-a", test_content_hash, &.{.{ .path = "bin/tool" }});
    defer allocator.free(kept.store_path);
    const added = try writeTestPackage(allocator, store_root, "pkg-b", test_content_hash_b, &.{.{ .path = "bin/tool" }});
    defer allocator.free(added.store_path);

    const profile_dir = try std.fs.path.join(allocator, &.{ test_env.path, "profiles", "dev" });
    defer allocator.free(profile_dir);
    try path.ensureDirExists(profile_dir);
    const parent = try createGeneration(&test_env.ctx, profile_dir, store_root, &.{kept}, null);

    try std.testing.expectError(
        ProfileError.PathConflict,
        createGeneration(&test_env.ctx, profile_dir, store_root, &.{ kept, added }, parent),
    );

    const abandoned_generation = try generation.getGenerationPath(allocator, profile_dir, parent + 1);
    defer allocator.free(abandoned_generation);
    try std.testing.expect(!path.fileExists(abandoned_generation));
    const abandoned_staging = try allocator.print("{s}.staging", .{abandoned_generation});
    defer allocator.free(abandoned_staging);
    try std.testing.expect(!path.fileExists(abandoned_staging));
}

test "createGeneration realization indices match manifest package order" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const allocator = test_env.ctx.allocator;
    const store_root = try std.fs.path.join(allocator, &.{ test_env.path, "mere", "store" });
    defer allocator.free(store_root);
    try path.ensureDirExists(store_root);

    // Create two packages with names that sort differently than input order
    const pkg_z_hash = "aaaa000000000000000000000000000000000000000000000000000000000000";
    const pkg_a_hash = "bbbb000000000000000000000000000000000000000000000000000000000000";
    const pkg_z_path = try std.fs.path.join(allocator, &.{ store_root, pkg_z_hash ++ "-zzz-1.0" });
    defer allocator.free(pkg_z_path);
    const pkg_a_path = try std.fs.path.join(allocator, &.{ store_root, pkg_a_hash ++ "-aaa-1.0" });
    defer allocator.free(pkg_a_path);

    // pkg "zzz" has bin/ztool
    const z_bin = try std.fs.path.join(allocator, &.{ pkg_z_path, "bin" });
    defer allocator.free(z_bin);
    try path.ensureDirExists(z_bin);
    const z_file = try std.fs.path.join(allocator, &.{ z_bin, "ztool" });
    defer allocator.free(z_file);
    {
        var f = try std.Io.Dir.createFileAbsolute(path.currentIo(), z_file, .{});
        defer f.close(path.currentIo());
        try f.writeStreamingAll(path.currentIo(), "z");
    }
    try writeProjectionForTestPackage(allocator, pkg_z_path);

    // pkg "aaa" has bin/atool
    const a_bin = try std.fs.path.join(allocator, &.{ pkg_a_path, "bin" });
    defer allocator.free(a_bin);
    try path.ensureDirExists(a_bin);
    const a_file = try std.fs.path.join(allocator, &.{ a_bin, "atool" });
    defer allocator.free(a_file);
    {
        var f = try std.Io.Dir.createFileAbsolute(path.currentIo(), a_file, .{});
        defer f.close(path.currentIo());
        try f.writeStreamingAll(path.currentIo(), "a");
    }
    try writeProjectionForTestPackage(allocator, pkg_a_path);

    const profile_dir = try std.fs.path.join(allocator, &.{ test_env.path, "profiles", "dev" });
    defer allocator.free(profile_dir);
    try path.ensureDirExists(profile_dir);

    // Pass packages in REVERSE alphabetical order (zzz first, aaa second)
    const packages = [_]generation.PackageEntry{
        .{ .name = "zzz", .version = "1.0", .release = 1, .arch = "x86_64", .store_path = pkg_z_path, .content_hash = pkg_z_hash },
        .{ .name = "aaa", .version = "1.0", .release = 1, .arch = "x86_64", .store_path = pkg_a_path, .content_hash = pkg_a_hash },
    };

    const gen_num = try createGeneration(&test_env.ctx, profile_dir, store_root, &packages, null);
    try std.testing.expectEqual(@as(u32, 1), gen_num);

    const gen_path = try std.fs.path.join(allocator, &.{ profile_dir, "gen-1" });
    defer allocator.free(gen_path);

    // Read manifest — packages should be sorted alphabetically
    var manifest = try generation.readManifest(&test_env.ctx, store_root, gen_path);
    defer manifest.deinit();
    try std.testing.expectEqual(@as(usize, 2), manifest.packages.items.len);
    try std.testing.expectEqualStrings("aaa", manifest.packages.items[0].name);
    try std.testing.expectEqualStrings("zzz", manifest.packages.items[1].name);

    // Read realization — owner indices must match manifest order
    var realization = try generation.readRealization(allocator, gen_path);
    defer realization.deinit();

    for (realization.entries.items) |entry| {
        if (std.mem.eql(u8, entry.path, "bin/atool")) {
            // "aaa" is manifest index 0
            try std.testing.expectEqual(@as(u32, 0), entry.owner_package_index);
        } else if (std.mem.eql(u8, entry.path, "bin/ztool")) {
            // "zzz" is manifest index 1
            try std.testing.expectEqual(@as(u32, 1), entry.owner_package_index);
        }
    }
}

test "createProfile creates profile directory" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const allocator = test_env.ctx.allocator;

    // Create base profiles directory
    const profiles_dir = try std.fs.path.join(allocator, &.{ test_env.path, "profiles" });
    defer allocator.free(profiles_dir);
    try path.ensureDirExists(profiles_dir);

    // Create a profile
    const profile_dir = try createProfile(&test_env.ctx, profiles_dir, "dev");
    defer allocator.free(profile_dir);

    // Verify it was created by opening it
    var dir = try path.openExistingDir(profile_dir);
    dir.close(path.currentIo());

    // Verify path is correct
    const expected = try std.fs.path.join(allocator, &.{ profiles_dir, "dev" });
    defer allocator.free(expected);
    try std.testing.expectEqualStrings(expected, profile_dir);
}

// Spec #19.2: etc/ paths excluded from profile realization
test "buildProfile skips etc/ paths" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const allocator = test_env.ctx.allocator;

    // Create store structure
    const store_root = try std.fs.path.join(allocator, &.{ test_env.path, "store" });
    defer allocator.free(store_root);

    const pkg_path = try std.fs.path.join(allocator, &.{ store_root, "abc-test-1.0" });
    defer allocator.free(pkg_path);
    try path.ensureDirExists(pkg_path);

    // Create etc/ directory with a config file (should be skipped)
    const etc_dir = try std.fs.path.join(allocator, &.{ pkg_path, "etc" });
    defer allocator.free(etc_dir);
    try path.ensureDirExists(etc_dir);

    const etc_file = try std.fs.path.join(allocator, &.{ etc_dir, "config.conf" });
    defer allocator.free(etc_file);
    {
        var f = try std.Io.Dir.createFileAbsolute(path.currentIo(), etc_file, .{});
        try f.writeStreamingAll(path.currentIo(), "config");
        f.close(path.currentIo());
    }

    // Create etc-defaults/ directory with a template (should be included)
    const etc_defaults_dir = try std.fs.path.join(allocator, &.{ pkg_path, "etc-defaults" });
    defer allocator.free(etc_defaults_dir);
    try path.ensureDirExists(etc_defaults_dir);

    const etc_defaults_file = try std.fs.path.join(allocator, &.{ etc_defaults_dir, "template.conf" });
    defer allocator.free(etc_defaults_file);
    {
        var f = try std.Io.Dir.createFileAbsolute(path.currentIo(), etc_defaults_file, .{});
        try f.writeStreamingAll(path.currentIo(), "template");
        f.close(path.currentIo());
    }

    // Create a regular file that should be included
    const bin_dir = try std.fs.path.join(allocator, &.{ pkg_path, "bin" });
    defer allocator.free(bin_dir);
    try path.ensureDirExists(bin_dir);

    const bin_file = try std.fs.path.join(allocator, &.{ bin_dir, "tool" });
    defer allocator.free(bin_file);
    {
        var f = try std.Io.Dir.createFileAbsolute(path.currentIo(), bin_file, .{});
        try f.writeStreamingAll(path.currentIo(), "tool");
        f.close(path.currentIo());
    }

    try writeProjectionForTestPackage(allocator, pkg_path);

    // Create profile directory
    const profile_root = try std.fs.path.join(allocator, &.{ test_env.path, "profiles", "system-1" });
    defer allocator.free(profile_root);
    try path.ensureDirExists(profile_root);

    // Build profile
    var result = try buildProfile(allocator, &test_env.ctx, profile_root, store_root, &.{testPackageEntry("test", pkg_path)});
    defer result.deinit();

    // Should have 2 symlinks: bin/tool and etc-defaults/template.conf
    try std.testing.expect(!result.conflicts.hasConflicts());
    try std.testing.expectEqual(@as(usize, 2), result.stats.total_entries);
    try std.testing.expectEqual(@as(usize, 2), result.stats.materialized_entries);
    try std.testing.expectEqual(@as(usize, 0), result.stats.reused_entries);

    // Verify etc/config.conf was NOT linked
    const etc_link = try std.fs.path.join(allocator, &.{ profile_root, "etc", "config.conf" });
    defer allocator.free(etc_link);
    try std.testing.expect(!path.fileExists(etc_link));

    // Verify etc-defaults/template.conf WAS linked
    const etc_defaults_link = try std.fs.path.join(allocator, &.{ profile_root, "etc-defaults", "template.conf" });
    defer allocator.free(etc_defaults_link);
    try std.testing.expect(path.fileExists(etc_defaults_link));

    // Verify bin/tool WAS linked
    const bin_link = try std.fs.path.join(allocator, &.{ profile_root, "bin", "tool" });
    defer allocator.free(bin_link);
    try std.testing.expect(path.fileExists(bin_link));
}

test "buildProfile rejects packages missing projection.v1" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const allocator = test_env.ctx.allocator;

    // Create store structure
    const store_root = try std.fs.path.join(allocator, &.{ test_env.path, "store" });
    defer allocator.free(store_root);

    const pkg_path = try std.fs.path.join(allocator, &.{ store_root, "abc-badpkg-1.0" });
    defer allocator.free(pkg_path);
    try path.ensureDirExists(pkg_path);

    const bin_dir = try std.fs.path.join(allocator, &.{ pkg_path, "bin" });
    defer allocator.free(bin_dir);
    try path.ensureDirExists(bin_dir);

    const tool_path = try std.fs.path.join(allocator, &.{ bin_dir, "tool" });
    defer allocator.free(tool_path);
    {
        var f = try std.Io.Dir.createFileAbsolute(path.currentIo(), tool_path, .{});
        try f.writeStreamingAll(path.currentIo(), "tool");
        f.close(path.currentIo());
    }

    // Create profile directory
    const profile_root = try std.fs.path.join(allocator, &.{ test_env.path, "profiles", "system-1" });
    defer allocator.free(profile_root);
    try path.ensureDirExists(profile_root);

    const result = buildProfile(allocator, &test_env.ctx, profile_root, store_root, &.{testPackageEntry("badpkg", pkg_path)});
    try std.testing.expectError(ProfileError.InvalidStoreLayout, result);
}

test "buildProfile preserves existing symlink when atomic replacement cannot start" {
    if (std.os.linux.geteuid() == 0) return error.SkipZigTest;

    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const allocator = test_env.ctx.allocator;

    const store_root = try std.fs.path.join(allocator, &.{ test_env.path, "store" });
    defer allocator.free(store_root);
    const pkg_path = try std.fs.path.join(allocator, &.{ store_root, "abc-test-1.0" });
    defer allocator.free(pkg_path);
    const bin_dir = try std.fs.path.join(allocator, &.{ pkg_path, "bin" });
    defer allocator.free(bin_dir);
    try path.ensureDirExists(bin_dir);

    const file_path = try std.fs.path.join(allocator, &.{ bin_dir, "tool" });
    defer allocator.free(file_path);
    {
        var f = try std.Io.Dir.createFileAbsolute(path.currentIo(), file_path, .{});
        defer f.close(path.currentIo());
        try f.writeStreamingAll(path.currentIo(), "tool");
    }

    try writeProjectionForTestPackage(allocator, pkg_path);

    const profile_root = try std.fs.path.join(allocator, &.{ test_env.path, "profiles", "system-atomic" });
    defer allocator.free(profile_root);
    const profile_bin = try std.fs.path.join(allocator, &.{ profile_root, "bin" });
    defer allocator.free(profile_bin);
    try path.ensureDirExists(profile_bin);

    const link_path = try std.fs.path.join(allocator, &.{ profile_bin, "tool" });
    defer allocator.free(link_path);
    {
        var dir = try path.openExistingDir(profile_bin);
        defer dir.close(path.currentIo());
        try dir.symLink(path.currentIo(), "/existing/target", "tool", .{});
    }

    // Deny write in parent dir to force temp-symlink creation failure.
    var profile_bin_dir = try path.openExistingDir(profile_bin);
    defer profile_bin_dir.close(path.currentIo());
    try profile_bin_dir.setPermissions(path.currentIo(), .fromMode(0o555));
    defer profile_bin_dir.setPermissions(path.currentIo(), .fromMode(0o755)) catch {};

    const result = buildProfile(allocator, &test_env.ctx, profile_root, store_root, &.{testPackageEntry("test", pkg_path)});
    if (result) |success| {
        var owned = success;
        defer owned.deinit();
        return error.TestExpectedError;
    } else |err| {
        try std.testing.expectEqual(ProfileError.PermissionDenied, err);
    }

    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const target_len = try std.Io.Dir.readLinkAbsolute(path.currentIo(), link_path, &buf);
    try std.testing.expectEqualStrings("/existing/target", buf[0..target_len]);
}

test "PathConflictDetector detects conflicts" {
    const allocator = std.testing.allocator;

    var detector = PathConflictDetector.init(allocator);
    defer detector.deinit();

    const result1 = try detector.recordPath("usr/bin/foo", "/store/pkg1", "pkg1");
    try std.testing.expectEqual(PathConflictDetector.RecordResult.added, result1);

    const result2 = try detector.recordPath("usr/bin/foo", "/store/pkg1", "pkg1");
    try std.testing.expectEqual(PathConflictDetector.RecordResult.already_present, result2);

    const result3 = try detector.recordPath("usr/bin/foo", "/store/pkg2", "pkg2");
    try std.testing.expectEqual(PathConflictDetector.RecordResult.conflict, result3);

    try std.testing.expect(detector.hasConflicts());
    try std.testing.expectEqual(@as(usize, 1), detector.conflictCount());

    const conflicts = detector.getConflicts();
    try std.testing.expectEqualStrings("usr/bin/foo", conflicts[0].path);
    try std.testing.expectEqualStrings("pkg1", conflicts[0].package_a);
    try std.testing.expectEqualStrings("pkg2", conflicts[0].package_b);
    try std.testing.expectEqualStrings("/store/pkg1/usr/bin/foo", conflicts[0].target_a);
    try std.testing.expectEqualStrings("/store/pkg2/usr/bin/foo", conflicts[0].target_b);
}

test "PathConflictDetector no conflict for different paths" {
    const allocator = std.testing.allocator;

    var detector = PathConflictDetector.init(allocator);
    defer detector.deinit();

    const result1 = try detector.recordPath("usr/bin/foo", "/store/pkg1", "pkg1");
    try std.testing.expectEqual(PathConflictDetector.RecordResult.added, result1);

    const result2 = try detector.recordPath("usr/bin/bar", "/store/pkg2", "pkg2");
    try std.testing.expectEqual(PathConflictDetector.RecordResult.added, result2);

    try std.testing.expect(!detector.hasConflicts());
}

test "PathConflictDetector multiple conflicts" {
    const allocator = std.testing.allocator;

    var detector = PathConflictDetector.init(allocator);
    defer detector.deinit();

    _ = try detector.recordPath("usr/bin/foo", "/store/pkg1", "pkg1");
    _ = try detector.recordPath("usr/bin/foo", "/store/pkg2", "pkg2");

    _ = try detector.recordPath("usr/lib/libbar.so", "/store/pkg1", "pkg1");
    _ = try detector.recordPath("usr/lib/libbar.so", "/store/pkg3", "pkg3");

    try std.testing.expectEqual(@as(usize, 2), detector.conflictCount());
}

test "PathConflictDetector formatAllConflicts" {
    const allocator = std.testing.allocator;

    var detector = PathConflictDetector.init(allocator);
    defer detector.deinit();

    _ = try detector.recordPath("usr/bin/foo", "/store/pkg1", "pkg1");
    _ = try detector.recordPath("usr/bin/foo", "/store/pkg2", "pkg2");

    const msg = try detector.formatAllConflicts(allocator);
    defer allocator.free(msg);

    try std.testing.expect(std.mem.indexOf(u8, msg, "1 path conflict(s) detected") != null);
    try std.testing.expect(std.mem.indexOf(u8, msg, "usr/bin/foo") != null);
    try std.testing.expect(std.mem.indexOf(u8, msg, "pkg1") != null);
    try std.testing.expect(std.mem.indexOf(u8, msg, "pkg2") != null);
}

test "PathConflict format message" {
    const allocator = std.testing.allocator;

    const conflict = PathConflict{
        .path = "/usr/bin/foo",
        .package_a = "pkg1",
        .package_b = "pkg2",
        .target_a = "/store/pkg1/usr/bin/foo",
        .target_b = "/store/pkg2/usr/bin/foo",
    };

    const msg = try conflict.format(allocator);
    defer allocator.free(msg);

    try std.testing.expect(std.mem.indexOf(u8, msg, "path conflict") != null);
    try std.testing.expect(std.mem.indexOf(u8, msg, "/usr/bin/foo") != null);
    try std.testing.expect(std.mem.indexOf(u8, msg, "pkg1") != null);
    try std.testing.expect(std.mem.indexOf(u8, msg, "pkg2") != null);
}

/// Every entry of a generation with its link target, and the bytes of its
/// realization index: what must not depend on how the generation was reached.
/// The caller passes an arena.
fn describeGeneration(arena: std.mem.Allocator, gen_path: []const u8) ![]const u8 {
    const io = path.currentIo();
    var dir = try std.Io.Dir.openDirAbsolute(io, gen_path, .{ .iterate = true });
    defer dir.close(io);
    var walker = try dir.walk(arena);
    defer walker.deinit();
    var lines: std.ArrayList([]const u8) = .empty;
    while (try walker.next(io)) |entry| {
        // The generation's own number and parent are recorded here.
        if (std.mem.eql(u8, entry.path, "profile.kdl")) continue;
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const target = if (entry.kind == .sym_link) buf[0..try entry.dir.readLink(io, entry.basename, &buf)] else "";
        try lines.append(arena, try arena.print("{s} {s} {s}", .{ entry.path, @tagName(entry.kind), target }));
    }
    std.mem.sort([]const u8, lines.items, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lessThan);

    const realization = try generation.readRealization(arena, gen_path);
    for (realization.entries.items) |entry| {
        try lines.append(arena, try arena.print("{s} owner {d}", .{ entry.path, entry.owner_package_index }));
    }
    return std.mem.join(arena, "\n", lines.items);
}

test "createGeneration builds the same generation whatever its parent holds" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = path.currentIo();
    const ctx = &test_env.ctx;

    const store_root = try std.fs.path.join(arena, &.{ test_env.path, "mere", "store" });
    const a = try writeTestPackage(arena, store_root, "aaa", test_content_hash, &.{.{ .path = "bin/atool" }});
    const b = try writeTestPackage(arena, store_root, "bbb", test_content_hash_b, &.{.{ .path = "bin/btool" }});

    const IndexRow = struct { []const u8, u32 };
    const Tamper = union(enum) {
        nothing,
        /// Replace the parent's realization index with these rows.
        index: []const IndexRow,
        index_missing,
        index_malformed,
        /// Replace the parent's `bin/btool`.
        entry_missing,
        entry_is_file,
        entry_target: []const u8,
    };
    const cases = [_]struct {
        parent: []const generation.PackageEntry,
        tamper: Tamper,
        next: []const generation.PackageEntry,
    }{
        .{ .parent = &.{ a, b }, .tamper = .nothing, .next = &.{ b, a } },
        .{ .parent = &.{a}, .tamper = .{ .index = &.{ .{ "bin/atool", 0 }, .{ "bin/btool", 0 } } }, .next = &.{ a, b } },
        .{ .parent = &.{ a, b }, .tamper = .{ .index = &.{ .{ "bin/atool", 0 }, .{ "bin/btool", 0 } } }, .next = &.{ a, b } },
        .{ .parent = &.{ a, b }, .tamper = .{ .index = &.{.{ "bin/atool", 0 }} }, .next = &.{ a, b } },
        .{ .parent = &.{ a, b }, .tamper = .{ .index = &.{ .{ "bin/atool", 0 }, .{ "bin/btool", 9 } } }, .next = &.{ a, b } },
        .{ .parent = &.{ a, b }, .tamper = .{ .index = &.{ .{ "bin/atool", 0 }, .{ "bin/btool", 0 } } }, .next = &.{a} },
        .{ .parent = &.{ a, b }, .tamper = .index_missing, .next = &.{ a, b } },
        .{ .parent = &.{ a, b }, .tamper = .index_malformed, .next = &.{ a, b } },
        .{ .parent = &.{ a, b }, .tamper = .entry_missing, .next = &.{ a, b } },
        .{ .parent = &.{ a, b }, .tamper = .entry_is_file, .next = &.{ a, b } },
        .{ .parent = &.{ a, b }, .tamper = .{ .entry_target = "/mere/store/other/bin/btool" }, .next = &.{ a, b } },
    };

    var failed: usize = 0;
    for (cases, 0..) |case, i| {
        const fresh_dir = try arena.print("{s}/profiles/fresh-{d}", .{ test_env.path, i });
        try path.ensureDirExists(fresh_dir);
        const fresh = try createGeneration(ctx, fresh_dir, store_root, case.next, null);
        const expected = try describeGeneration(arena, try generation.getGenerationPath(arena, fresh_dir, fresh));

        const profile_dir = try arena.print("{s}/profiles/child-{d}", .{ test_env.path, i });
        try path.ensureDirExists(profile_dir);
        const parent = try createGeneration(ctx, profile_dir, store_root, case.parent, null);
        const parent_path = try generation.getGenerationPath(arena, profile_dir, parent);
        var parent_dir = try path.openExistingDir(parent_path);
        defer parent_dir.close(io);
        switch (case.tamper) {
            .nothing => {},
            .index => |rows| {
                var index = generation.RealizationData.init(arena);
                for (rows) |row| try index.addEntry(row[0], row[1]);
                try index.canonicalize();
                try parent_dir.deleteFile(io, generation.REALIZATION_FILENAME);
                try parent_dir.writeFile(io, .{ .sub_path = generation.REALIZATION_FILENAME, .data = try index.encode(arena) });
            },
            .index_missing => try parent_dir.deleteFile(io, generation.REALIZATION_FILENAME),
            .index_malformed => {
                try parent_dir.deleteFile(io, generation.REALIZATION_FILENAME);
                try parent_dir.writeFile(io, .{ .sub_path = generation.REALIZATION_FILENAME, .data = "not an index" });
            },
            .entry_missing => try parent_dir.deleteFile(io, "bin/btool"),
            .entry_is_file => {
                try parent_dir.deleteFile(io, "bin/btool");
                try parent_dir.writeFile(io, .{ .sub_path = "bin/btool", .data = "not a link" });
            },
            .entry_target => |target| {
                try parent_dir.deleteFile(io, "bin/btool");
                try parent_dir.symLink(io, target, "bin/btool", .{});
            },
        }

        const child = createGeneration(ctx, profile_dir, store_root, case.next, parent) catch |err| {
            std.debug.print("case {d} ({s}): {s}\n", .{ i, @tagName(case.tamper), @errorName(err) });
            ctx.resetDiagnostics();
            failed += 1;
            continue;
        };
        const actual = try describeGeneration(arena, try generation.getGenerationPath(arena, profile_dir, child));
        if (!std.mem.eql(u8, expected, actual)) {
            std.debug.print("case {d} ({s}) expected:\n{s}\nactual:\n{s}\n", .{ i, @tagName(case.tamper), expected, actual });
            failed += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 0), failed);
}

test "createGeneration does not depend on the generations in between" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ctx = &test_env.ctx;

    const store_root = try std.fs.path.join(arena, &.{ test_env.path, "mere", "store" });
    const a = try writeTestPackage(arena, store_root, "aaa", test_content_hash, &.{
        .{ .path = "share/common/a" },
        .{ .path = "lib/liba.so.1" },
        .{ .path = "lib/liba.so", .link = "liba.so.1" },
    });
    const b = try writeTestPackage(arena, store_root, "bbb", test_content_hash_b, &.{
        .{ .path = "share/common/b" },
        .{ .path = "bin/tool" },
    });
    const c = try writeTestPackage(arena, store_root, "bbb", "c0c0c00000000000000000000000000000000000000000000000000000000000", &.{
        .{ .path = "share/common/b" },
        .{ .path = "bin/new-tool" },
    });

    const profile_dir = try std.fs.path.join(arena, &.{ test_env.path, "profiles", "dev" });
    try path.ensureDirExists(profile_dir);
    const selections = [_][]const generation.PackageEntry{ &.{ a, b }, &.{ c, a }, &.{}, &.{ b, a }, &.{c}, &.{ b, a } };
    var parent: ?u32 = null;
    for (selections, 0..) |selection, i| {
        parent = try createGeneration(ctx, profile_dir, store_root, selection, parent);
        const fresh_dir = try arena.print("{s}/profiles/fresh-{d}", .{ test_env.path, i });
        try path.ensureDirExists(fresh_dir);
        const fresh = try createGeneration(ctx, fresh_dir, store_root, selection, null);
        try std.testing.expectEqualStrings(
            try describeGeneration(arena, try generation.getGenerationPath(arena, fresh_dir, fresh)),
            try describeGeneration(arena, try generation.getGenerationPath(arena, profile_dir, parent.?)),
        );
    }
}

test "generation realizers use contributor inputs and block publication on failure" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }
    const allocator = test_env.ctx.allocator;
    const store_root = try std.fs.path.join(allocator, &.{ test_env.path, "mere", "store" });
    defer allocator.free(store_root);
    const profile_dir = try std.fs.path.join(allocator, &.{ test_env.path, "profiles", "test" });
    defer allocator.free(profile_dir);
    try path.ensureDirExists(store_root);
    try path.ensureDirExists(profile_dir);

    const provider_path = try std.fs.path.join(allocator, &.{ store_root, "provider-glib" });
    defer allocator.free(provider_path);
    const provider_bin = try std.fs.path.join(allocator, &.{ provider_path, "usr", "bin" });
    defer allocator.free(provider_bin);
    try path.ensureDirExists(provider_bin);
    const executable_path = try std.fs.path.join(allocator, &.{ provider_bin, "glib-compile-schemas" });
    defer allocator.free(executable_path);
    var executable = try std.Io.Dir.createFileAbsolute(path.currentIo(), executable_path, .{});
    executable.close(path.currentIo());

    var provider_meta = meta.Data.init(allocator);
    defer provider_meta.deinit();
    var realizer = meta.Realizer.init();
    realizer.name = try allocator.dupe(u8, "glib-schemas");
    try realizer.inputs.append(allocator, try allocator.dupe(u8, "usr/share/glib-2.0/schemas/*.xml"));
    try realizer.command.append(allocator, try allocator.dupe(u8, "/usr/bin/glib-compile-schemas"));
    try realizer.command.append(allocator, try allocator.dupe(u8, "usr/share/glib-2.0/schemas"));
    try provider_meta.realizers.append(allocator, realizer);
    var output_trigger = meta.Realizer.init();
    output_trigger.name = try allocator.dupe(u8, "generated-output-must-not-trigger");
    try output_trigger.inputs.append(allocator, try allocator.dupe(u8, "usr/share/glib-2.0/schemas/gschemas.compiled"));
    try output_trigger.command.append(allocator, try allocator.dupe(u8, "/usr/bin/glib-compile-schemas"));
    try provider_meta.realizers.append(allocator, output_trigger);
    try meta.writeFile(&test_env.ctx, provider_path, &provider_meta);
    try writeProjectionForTestPackage(allocator, provider_path);

    const contributor_path = try std.fs.path.join(allocator, &.{ store_root, "contributor-app" });
    defer allocator.free(contributor_path);
    const schemas_path = try std.fs.path.join(allocator, &.{ contributor_path, "usr", "share", "glib-2.0", "schemas" });
    defer allocator.free(schemas_path);
    try path.ensureDirExists(schemas_path);
    const schema_path = try std.fs.path.join(allocator, &.{ schemas_path, "app.xml" });
    defer allocator.free(schema_path);
    var schema = try std.Io.Dir.createFileAbsolute(path.currentIo(), schema_path, .{});
    schema.close(path.currentIo());
    try writeProjectionForTestPackage(allocator, contributor_path);

    const State = struct {
        calls: usize = 0,
        fail: bool = false,

        fn run(raw: ?*anyopaque, _: *Context, stage_path: []const u8, provider: []const u8, value: *const meta.Realizer) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.calls += 1;
            try std.testing.expect(std.mem.endsWith(u8, provider, "provider-glib"));
            try std.testing.expectEqualStrings("glib-schemas", value.name);
            if (self.fail) return error.InjectedRealizerFailure;
            const output = try std.fs.path.join(std.testing.allocator, &.{ stage_path, "usr", "share", "glib-2.0", "schemas", "gschemas.compiled" });
            defer std.testing.allocator.free(output);
            var file = try std.Io.Dir.createFileAbsolute(path.currentIo(), output, .{});
            defer file.close(path.currentIo());
            try file.writeStreamingAll(path.currentIo(), "compiled");
        }
    };

    const packages = [_]generation.PackageEntry{
        testPackageEntry("glib", provider_path),
        testPackageEntry("app", contributor_path),
    };
    var state = State{};
    const gen1 = try createGenerationWithRealizerRunner(
        &test_env.ctx,
        profile_dir,
        store_root,
        &packages,
        null,
        .{ .context = &state, .runFn = State.run },
    );
    try std.testing.expectEqual(@as(u32, 1), gen1);
    try std.testing.expectEqual(@as(usize, 1), state.calls);
    // The first command created gschemas.compiled, but trigger applicability was
    // snapshotted before execution, so it did not activate the second realizer.
    const output_path = try std.fs.path.join(allocator, &.{ profile_dir, "gen-1", "usr", "share", "glib-2.0", "schemas", "gschemas.compiled" });
    defer allocator.free(output_path);
    try std.Io.Dir.accessAbsolute(path.currentIo(), output_path, .{});

    // A provider without matching contributor inputs is valid and is skipped.
    _ = try createGenerationWithRealizerRunner(
        &test_env.ctx,
        profile_dir,
        store_root,
        &.{testPackageEntry("glib", provider_path)},
        gen1,
        .{ .context = &state, .runFn = State.run },
    );
    try std.testing.expectEqual(@as(usize, 1), state.calls);

    // A failed realizer leaves neither a selectable generation nor staging.
    state.fail = true;
    try std.testing.expectError(
        ProfileError.FileSystem,
        createGenerationWithRealizerRunner(
            &test_env.ctx,
            profile_dir,
            store_root,
            &packages,
            2,
            .{ .context = &state, .runFn = State.run },
        ),
    );
    const failed_generation = try std.fs.path.join(allocator, &.{ profile_dir, "gen-3" });
    defer allocator.free(failed_generation);
    const failed_staging = try std.fs.path.join(allocator, &.{ profile_dir, "gen-3.staging" });
    defer allocator.free(failed_staging);
    try std.testing.expect(!path.fileExists(failed_generation));
    try std.testing.expect(!path.fileExists(failed_staging));
}

test "a realizer whose inputs cannot be searched says which directory" {
    if (std.os.linux.geteuid() == 0) return error.SkipZigTest;
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }
    const ctx = &test_env.ctx;
    const allocator = ctx.allocator;
    _ = allocator;
    try test_env.tmp.dir.createDirPath(path.currentIo(), "stage/closed");
    const stage_path = try std.fs.path.join(ctx.allocator, &.{ test_env.path, "stage" });
    defer ctx.allocator.free(stage_path);
    const closed = try ctx.allocator.printSentinel("{s}/closed", .{stage_path}, 0);
    defer ctx.allocator.free(closed);
    try std.testing.expectEqual(@as(c_int, 0), std.c.chmod(closed, 0));
    defer _ = std.c.chmod(closed, 0o755);

    try std.testing.expectError(ProfileError.PermissionDenied, realizerApplies(ctx, stage_path, &.{"usr/share/*"}));
    try errors.expectExplained(ctx, error.PermissionDenied, .{ .subject = "stage", .details = "AccessDenied" });
}
