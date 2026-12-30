const std = @import("std");
const mere = @import("mere.zig");
const Context = mere.Context;
const generation = @import("generation.zig");
const errors = @import("errors.zig");
const path = @import("path.zig");
const path_safety = @import("path_safety.zig");
const version = @import("version.zig");

/// Template handling error set
const Std = errors.StandardErrors;
pub const EtcError = Std.OutOfMemory || Std.FileSystem || Std.PermissionDenied || error{DuplicateTemplate}; // Two packages provide same /etc path
pub const ActiveStatusError = EtcError || error{NoActiveGeneration};
pub const ActiveLookupError = ActiveStatusError || error{TemplateNotFound};

pub const TemplateState = enum {
    missing,
    identical,
    different,
};

pub const TemplateEntry = struct {
    relative_path: []const u8,
    source_path: []const u8,
    etc_path: []const u8,
    package_name: []const u8,
    state: TemplateState,
    source_link: ?[]const u8,
    live_kind: ?std.Io.File.Kind,
    live_link: ?[]const u8,

    pub fn deinit(self: *TemplateEntry, allocator: std.mem.Allocator) void {
        allocator.free(self.relative_path);
        allocator.free(self.source_path);
        allocator.free(self.etc_path);
        allocator.free(self.package_name);
        if (self.source_link) |target| allocator.free(target);
        if (self.live_link) |target| allocator.free(target);
    }
};

pub const TemplateStatus = struct {
    missing: usize,
    identical: usize,
    differing: usize,
    entries: std.ArrayList(TemplateEntry),
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator) TemplateStatus {
        return .{
            .missing = 0,
            .identical = 0,
            .differing = 0,
            .entries = .empty,
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *TemplateStatus) void {
        for (self.entries.items) |*entry| {
            entry.deinit(self.allocator);
        }
        self.entries.deinit(self.allocator);
    }

    pub fn canonicalize(self: *TemplateStatus) void {
        std.mem.sort(TemplateEntry, self.entries.items, {}, lessThanTemplateEntry);
    }
};

pub const ActiveTemplateLookup = struct {
    requested_path: []const u8,
    status: TemplateStatus,
    entry_index: usize,

    pub fn deinit(self: *ActiveTemplateLookup) void {
        self.status.allocator.free(self.requested_path);
        self.status.deinit();
    }

    pub fn entry(self: *const ActiveTemplateLookup) *const TemplateEntry {
        return &self.status.entries.items[self.entry_index];
    }
};

/// Result of /etc template processing during activation.
pub const TemplateResult = struct {
    /// Number of templates copied (destination was missing)
    copied: usize,
    /// Number of templates skipped (destination identical)
    skipped: usize,
    /// Number of existing /etc files that differ from the active defaults
    differing: usize,
    /// Files created during this processing run (for rollback on failure)
    created_paths: std.ArrayList([]const u8),

    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator) TemplateResult {
        return TemplateResult{
            .copied = 0,
            .skipped = 0,
            .differing = 0,
            .created_paths = .empty,
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *TemplateResult) void {
        for (self.created_paths.items) |created_path| {
            self.allocator.free(created_path);
        }
        self.created_paths.deinit(self.allocator);
    }
};

const TemplateSource = struct {
    store_path: []const u8,
    package_name: []const u8,
};

fn mapStoreLockError(err: anyerror) EtcError {
    return switch (err) {
        error.OutOfMemory => EtcError.OutOfMemory,
        error.PermissionDenied, error.AccessDenied => EtcError.PermissionDenied,
        else => EtcError.FileSystem,
    };
}

/// Process all templates from a generation's packages. The public operation
/// owns the process-wide store lock; nested activation callers are reentrant.
pub fn processTemplates(
    ctx: *Context,
    manifest: *const generation.GenerationManifest,
    etc_dir: []const u8,
) EtcError!TemplateResult {
    ctx.acquireStoreLockForMutation() catch |err| return mapStoreLockError(err);
    defer ctx.releaseStoreLock();
    return processTemplatesLocked(ctx, manifest, etc_dir);
}

fn processTemplatesLocked(
    ctx: *Context,
    manifest: *const generation.GenerationManifest,
    etc_dir: []const u8,
) EtcError!TemplateResult {
    const allocator = ctx.allocator;
    var result = TemplateResult.init(allocator);
    errdefer {
        ctx.ignore(rollbackCreatedFilesLocked(ctx, etc_dir, &result), "removing /etc files created before a template failed");
        result.deinit();
    }

    var status = try collectStatus(ctx, manifest, etc_dir);
    defer status.deinit();

    for (status.entries.items) |entry| {
        switch (entry.state) {
            .missing => {
                try result.created_paths.ensureUnusedCapacity(allocator, 1);
                const created_copy = try allocator.dupe(u8, entry.relative_path);
                errdefer allocator.free(created_copy);
                const created = try createMissingTemplate(ctx, etc_dir, entry);
                if (created) {
                    result.created_paths.appendAssumeCapacity(created_copy);
                    result.copied += 1;
                } else {
                    allocator.free(created_copy);
                    result.differing += 1;
                }
            },
            .identical, .different => {},
        }
    }

    result.skipped = status.identical;
    result.differing += status.differing;

    return result;
}

pub fn collectStatus(
    ctx: *Context,
    manifest: *const generation.GenerationManifest,
    etc_dir: []const u8,
) EtcError!TemplateStatus {
    const allocator = ctx.allocator;
    var status = TemplateStatus.init(allocator);
    errdefer status.deinit();

    var seen_paths = std.StringHashMap(TemplateSource).init(allocator);
    defer {
        var iter = seen_paths.iterator();
        while (iter.next()) |entry| {
            allocator.free(entry.key_ptr.*);
        }
        seen_paths.deinit();
    }

    const package_order = try buildSortedPackageOrder(allocator, manifest);
    defer allocator.free(package_order);

    for (package_order) |pkg_index| {
        const pkg = manifest.packages.items[pkg_index];
        try collectPackageTemplates(ctx, pkg.store_path, pkg.name, etc_dir, &seen_paths, &status);
    }

    status.canonicalize();
    return status;
}

pub fn collectActiveStatus(ctx: *Context) ActiveStatusError!TemplateStatus {
    const etc_dir = std.fs.path.join(ctx.allocator, &.{ ctx.root_path, "etc" }) catch {
        return ActiveStatusError.OutOfMemory;
    };
    defer ctx.allocator.free(etc_dir);

    var manifest = loadActiveSystemManifest(ctx) catch |err| switch (err) {
        error.NoActiveGeneration => return error.NoActiveGeneration,
        error.OutOfMemory => return ActiveStatusError.OutOfMemory,
        error.PermissionDenied => return ActiveStatusError.PermissionDenied,
        error.FileSystem => return ActiveStatusError.FileSystem,
    };
    defer manifest.deinit();

    return collectStatus(ctx, &manifest, etc_dir) catch |err| switch (err) {
        error.OutOfMemory => return ActiveStatusError.OutOfMemory,
        error.PermissionDenied => return ActiveStatusError.PermissionDenied,
        error.DuplicateTemplate => return ActiveStatusError.DuplicateTemplate,
        else => return ActiveStatusError.FileSystem,
    };
}

pub fn lookupActiveTemplate(ctx: *Context, raw_path: []const u8) ActiveLookupError!ActiveTemplateLookup {
    const requested_path = resolveRequestedEtcPath(ctx, raw_path) catch |err| switch (err) {
        error.OutOfMemory => return ActiveLookupError.OutOfMemory,
    };
    errdefer ctx.allocator.free(requested_path);

    var status = collectActiveStatus(ctx) catch |err| switch (err) {
        error.NoActiveGeneration => return error.NoActiveGeneration,
        error.OutOfMemory => return ActiveLookupError.OutOfMemory,
        error.PermissionDenied => return ActiveLookupError.PermissionDenied,
        error.DuplicateTemplate => return ActiveLookupError.DuplicateTemplate,
        else => return ActiveLookupError.FileSystem,
    };
    errdefer status.deinit();

    for (status.entries.items, 0..) |entry, idx| {
        if (std.mem.eql(u8, entry.etc_path, requested_path)) {
            return .{
                .requested_path = requested_path,
                .status = status,
                .entry_index = idx,
            };
        }
    }

    return error.TemplateNotFound;
}

/// Remove files created during template processing, in reverse order. The
/// public operation owns the process-wide store lock.
pub fn rollbackCreatedFiles(ctx: *Context, etc_dir: []const u8, result: *const TemplateResult) EtcError!void {
    ctx.acquireStoreLockForMutation() catch |err| return mapStoreLockError(err);
    defer ctx.releaseStoreLock();
    return rollbackCreatedFilesLocked(ctx, etc_dir, result);
}

fn rollbackCreatedFilesLocked(ctx: *Context, etc_dir: []const u8, result: *const TemplateResult) EtcError!void {
    var idx = result.created_paths.items.len;
    while (idx > 0) {
        idx -= 1;
        const relative_path = result.created_paths.items[idx];
        var parent = openEtcParent(etc_dir, relative_path, false) catch |err| switch (err) {
            error.FileNotFound, error.NotDir, error.SymLinkLoop => continue,
            else => return ctx.fail(mapStoreLockError(err), relative_path, "failed to open /etc activation parent for cleanup"),
        };
        defer parent.close(path.currentIo());
        parent.deleteFile(path.currentIo(), std.fs.path.basename(relative_path)) catch |err| switch (err) {
            error.FileNotFound => {},
            else => return ctx.fail(mapStoreLockError(err), relative_path, "failed cleaning up /etc activation entry"),
        };
    }
}

/// Collect template status from a single package's store path.
fn collectPackageTemplates(
    ctx: *Context,
    store_path: []const u8,
    package_name: []const u8,
    etc_dir: []const u8,
    seen_paths: *std.StringHashMap(TemplateSource),
    status: *TemplateStatus,
) EtcError!void {
    const allocator = ctx.allocator;
    // Build path to etc-defaults in this package
    const template_root = std.fs.path.join(allocator, &.{ store_path, "etc-defaults" }) catch {
        return EtcError.OutOfMemory;
    };
    defer allocator.free(template_root);

    // Check if etc-defaults exists in this package
    var template_dir = std.Io.Dir.openDirAbsolute(path.currentIo(), template_root, .{ .iterate = true }) catch |err| {
        return switch (err) {
            error.FileNotFound => {}, // No templates in this package, that's fine
            error.AccessDenied => {
                return ctx.fail(EtcError.PermissionDenied, template_root, "permission denied reading etc-defaults");
            },
            else => {
                return ctx.fail(EtcError.FileSystem, template_root, "failed to open etc-defaults");
            },
        };
    };
    defer template_dir.close(path.currentIo());

    // Walk the template directory recursively
    try walkTemplates(ctx, template_dir, template_root, "", package_name, etc_dir, seen_paths, status);
}

/// Recursively walk a template directory and process files.
fn walkTemplates(
    ctx: *Context,
    dir: std.Io.Dir,
    template_root: []const u8,
    relative_path: []const u8,
    package_name: []const u8,
    etc_dir: []const u8,
    seen_paths: *std.StringHashMap(TemplateSource),
    status: *TemplateStatus,
) EtcError!void {
    const allocator = ctx.allocator;
    var iter = dir.iterate();
    while (true) {
        const entry = iter.next(path.currentIo()) catch |err|
            return ctx.failFmt(EtcError.FileSystem, template_root, "failed to list /etc defaults in \"{s}\" ({s})", .{ relative_path, @errorName(err) });
        if (entry == null) break;
        const e = entry.?;

        // Build relative path for this entry
        const entry_rel_path = if (relative_path.len == 0)
            allocator.dupe(u8, e.name) catch return EtcError.OutOfMemory
        else
            std.fs.path.join(allocator, &.{ relative_path, e.name }) catch return EtcError.OutOfMemory;
        defer allocator.free(entry_rel_path);

        if (e.kind == .directory) {
            // Recurse into subdirectory
            var subdir = dir.openDir(path.currentIo(), e.name, .{ .iterate = true }) catch |err| {
                return switch (err) {
                    error.AccessDenied => {
                        return ctx.fail(EtcError.PermissionDenied, e.name, "permission denied opening template directory");
                    },
                    else => {
                        return ctx.fail(EtcError.FileSystem, e.name, "failed to open template directory");
                    },
                };
            };
            defer subdir.close(path.currentIo());
            try walkTemplates(ctx, subdir, template_root, entry_rel_path, package_name, etc_dir, seen_paths, status);
        } else if (e.kind == .file or e.kind == .sym_link) {
            try processTemplateFile(ctx, template_root, entry_rel_path, e.kind, package_name, etc_dir, seen_paths, status);
        }
    }
}

/// Process a single template file.
fn processTemplateFile(
    ctx: *Context,
    template_root: []const u8,
    relative_path: []const u8,
    kind: std.Io.File.Kind,
    package_name: []const u8,
    etc_dir: []const u8,
    seen_paths: *std.StringHashMap(TemplateSource),
    status: *TemplateStatus,
) EtcError!void {
    const allocator = ctx.allocator;
    if (seen_paths.get(relative_path)) |existing| {
        const detail = allocator.print(
            "duplicate /etc template path provided by packages '{s}' and '{s}'",
            .{ existing.package_name, package_name },
        ) catch return EtcError.OutOfMemory;
        defer allocator.free(detail);
        return ctx.fail(EtcError.DuplicateTemplate, relative_path, detail);
    }

    // Record this path
    const path_copy = allocator.dupe(u8, relative_path) catch return EtcError.OutOfMemory;
    seen_paths.put(path_copy, .{
        .store_path = template_root,
        .package_name = package_name,
    }) catch {
        allocator.free(path_copy);
        return EtcError.OutOfMemory;
    };

    // Build source and destination paths
    const src_path = std.fs.path.join(allocator, &.{ template_root, relative_path }) catch {
        return EtcError.OutOfMemory;
    };
    errdefer allocator.free(src_path);

    const dest_path = std.fs.path.join(allocator, &.{ etc_dir, relative_path }) catch {
        return EtcError.OutOfMemory;
    };
    errdefer allocator.free(dest_path);

    const source_link = if (kind == .sym_link) try readTemplateLink(ctx, template_root, src_path) else null;
    errdefer if (source_link) |target| allocator.free(target);
    const live = try inspectLiveTemplate(ctx, etc_dir, relative_path);
    errdefer if (live.link) |target| allocator.free(target);
    const state: TemplateState = if (live.kind == null)
        .missing
    else if (source_link) |target|
        (if (live.link != null and std.mem.eql(u8, target, live.link.?)) .identical else .different)
    else if (live.kind.? == .file and try filesIdentical(ctx, src_path, dest_path))
        .identical
    else
        .different;

    switch (state) {
        .missing => status.missing += 1,
        .identical => status.identical += 1,
        .different => status.differing += 1,
    }

    const owned_relative = try allocator.dupe(u8, relative_path);
    errdefer allocator.free(owned_relative);
    const owned_package = try allocator.dupe(u8, package_name);
    errdefer allocator.free(owned_package);
    try status.entries.append(allocator, .{
        .relative_path = owned_relative,
        .source_path = src_path,
        .etc_path = dest_path,
        .package_name = owned_package,
        .state = state,
        .source_link = source_link,
        .live_kind = live.kind,
        .live_link = live.link,
    });
}

/// Apply one active template. The public operation owns the process-wide
/// store lock.
pub fn applyTemplate(ctx: *Context, entry: *const TemplateEntry) EtcError!void {
    ctx.acquireStoreLockForMutation() catch |err| return mapStoreLockError(err);
    defer ctx.releaseStoreLock();
    const etc_dir = try std.fs.path.join(ctx.allocator, &.{ ctx.root_path, "etc" });
    defer ctx.allocator.free(etc_dir);
    return applyTemplateLocked(ctx, etc_dir, entry.relative_path, entry.source_path, entry.source_link);
}

fn applyTemplateLocked(ctx: *Context, etc_dir: []const u8, relative_path: []const u8, source_path: []const u8, source_link: ?[]const u8) EtcError!void {
    const io = path.currentIo();
    var parent = openEtcParent(etc_dir, relative_path, true) catch |err|
        return ctx.fail(mapStoreLockError(err), relative_path, "failed to open /etc parent directory");
    defer parent.close(io);
    const name = std.fs.path.basename(relative_path);
    const old_name = try ctx.allocator.print("{s}.old", .{name});
    defer ctx.allocator.free(old_name);

    const live_stat: ?std.Io.File.Stat = parent.statFile(io, name, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return ctx.fail(mapStoreLockError(err), relative_path, "failed to inspect /etc entry"),
    };
    if (live_stat) |stat| {
        if (stat.kind != .file and stat.kind != .sym_link) {
            return ctx.fail(EtcError.FileSystem, relative_path, "refusing to replace a non-file /etc entry");
        }
        parent.rename(name, parent, old_name, io) catch |err|
            return ctx.fail(mapStoreLockError(err), relative_path, "failed to back up existing /etc entry");
    }
    errdefer if (live_stat != null) {
        parent.renamePreserve(old_name, parent, name, io) catch |err| {
            // The previous file is still there, under another name: say where.
            mere.ui.emit.logFmtSeverity(ctx, null, .warn, "could not put {s}/{s} back ({s}); the previous file is {s}/{s}.old", .{
                etc_dir, relative_path, @errorName(err), etc_dir, relative_path,
            });
        };
    };
    installTemplate(parent, name, source_path, source_link) catch |err|
        return ctx.fail(mapStoreLockError(err), relative_path, "failed to install active /etc default");
}

fn buildSortedPackageOrder(
    allocator: std.mem.Allocator,
    manifest: *const generation.GenerationManifest,
) EtcError![]usize {
    const order = allocator.alloc(usize, manifest.packages.items.len) catch return EtcError.OutOfMemory;
    errdefer allocator.free(order);

    for (order, 0..) |*slot, idx| {
        slot.* = idx;
    }

    const Ctx = struct {
        manifest: *const generation.GenerationManifest,
    };

    std.mem.sort(usize, order, Ctx{ .manifest = manifest }, struct {
        fn lessThan(ctx: Ctx, a_idx: usize, b_idx: usize) bool {
            const a = ctx.manifest.packages.items[a_idx];
            const b = ctx.manifest.packages.items[b_idx];

            if (!std.mem.eql(u8, a.name, b.name)) {
                return std.mem.lessThan(u8, a.name, b.name);
            }

            // comparePackageVersions rejects malformed epochs ("1.0:",
            // "abc:1.0", an epoch overflowing u32). Those strings can reach
            // here from a package manifest, so `catch unreachable` turned a bad
            // version into a process abort. Fall back to a byte ordering, which
            // is deterministic and total for any input; this pass only needs a
            // stable order, not a semantically correct one.
            const version_order = version.comparePackageVersions(a.version, a.release, b.version, b.release) catch
                switch (std.mem.order(u8, a.version, b.version)) {
                    .lt => version.Order.less,
                    .eq => version.Order.equal,
                    .gt => version.Order.greater,
                };
            if (version_order != .equal) {
                return version_order == .less;
            }

            if (!std.mem.eql(u8, a.arch, b.arch)) {
                return std.mem.lessThan(u8, a.arch, b.arch);
            }

            return std.mem.lessThan(u8, a.store_path, b.store_path);
        }
    }.lessThan);

    return order;
}

fn loadActiveSystemManifest(ctx: *Context) error{ NoActiveGeneration, OutOfMemory, PermissionDenied, FileSystem }!generation.GenerationManifest {
    const profile_dir = std.fs.path.join(ctx.allocator, &.{ ctx.root_path, "mere", "profiles", "system" }) catch {
        return error.OutOfMemory;
    };
    defer ctx.allocator.free(profile_dir);

    const current = generation.getCurrentGeneration(profile_dir) catch |err| {
        return generationFailure(ctx, err, profile_dir, "find the active generation");
    } orelse {
        return error.NoActiveGeneration;
    };

    const gen_dir = generation.getGenerationPath(ctx.allocator, profile_dir, current) catch {
        return error.OutOfMemory;
    };
    defer ctx.allocator.free(gen_dir);

    const store_root = std.fs.path.join(ctx.allocator, &.{ ctx.root_path, "mere", "store" }) catch {
        return error.OutOfMemory;
    };
    defer ctx.allocator.free(store_root);

    return generation.readManifest(ctx.allocator, store_root, gen_dir) catch |err| {
        return generationFailure(ctx, err, gen_dir, "read the manifest of the active generation");
    };
}

fn generationFailure(ctx: *Context, err: generation.GenerationError, subject: []const u8, comptime doing: []const u8) error{ OutOfMemory, PermissionDenied, FileSystem } {
    const failure: error{ PermissionDenied, FileSystem } = switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.PermissionDenied => error.PermissionDenied,
        else => error.FileSystem,
    };
    return ctx.failFmt(failure, subject, "failed to " ++ doing ++ " ({s})", .{@errorName(err)});
}

fn resolveRequestedEtcPath(ctx: *Context, raw_path: []const u8) error{OutOfMemory}![]u8 {
    const etc_dir = std.fs.path.join(ctx.allocator, &.{ ctx.root_path, "etc" }) catch {
        return error.OutOfMemory;
    };
    defer ctx.allocator.free(etc_dir);

    if (std.mem.startsWith(u8, raw_path, "/etc/")) {
        return std.fs.path.join(ctx.allocator, &.{ ctx.root_path, raw_path[1..] }) catch error.OutOfMemory;
    }
    if (std.mem.startsWith(u8, raw_path, "etc/")) {
        return std.fs.path.join(ctx.allocator, &.{ ctx.root_path, raw_path }) catch error.OutOfMemory;
    }
    return std.fs.path.join(ctx.allocator, &.{ etc_dir, raw_path }) catch error.OutOfMemory;
}

fn lessThanTemplateEntry(_: void, a: TemplateEntry, b: TemplateEntry) bool {
    return std.mem.lessThan(u8, a.etc_path, b.etc_path);
}

/// Do not traverse an administrator symlink in a destination parent, even
/// when operating on an alternate root. Return a handle for leaf operations.
fn openEtcParent(etc_dir: []const u8, relative_path: []const u8, create: bool) !std.Io.Dir {
    const io = path.currentIo();
    const opts: std.Io.Dir.OpenOptions = .{ .follow_symlinks = false };
    var current = std.Io.Dir.openDirAbsolute(io, etc_dir, opts) catch |err| blk: {
        if (!create or err != error.FileNotFound) return err;
        std.Io.Dir.createDirAbsolute(io, etc_dir, .default_dir) catch |mk_err| {
            if (mk_err != error.PathAlreadyExists) return mk_err;
        };
        break :blk try std.Io.Dir.openDirAbsolute(io, etc_dir, opts);
    };
    errdefer current.close(io);
    var components = std.mem.tokenizeScalar(u8, std.fs.path.dirname(relative_path) orelse "", '/');
    while (components.next()) |component| {
        if (std.mem.eql(u8, component, ".") or std.mem.eql(u8, component, "..")) return error.InvalidInput;
        const next = current.openDir(io, component, opts) catch |err| blk: {
            if (!create or err != error.FileNotFound) return err;
            current.createDir(io, component, .default_dir) catch |mk_err| {
                if (mk_err != error.PathAlreadyExists) return mk_err;
            };
            break :blk try current.openDir(io, component, opts);
        };
        current.close(io);
        current = next;
    }
    return current;
}

const LiveTemplate = struct {
    kind: ?std.Io.File.Kind = null,
    link: ?[]const u8 = null,
};

fn inspectLiveTemplate(ctx: *Context, etc_dir: []const u8, relative_path: []const u8) EtcError!LiveTemplate {
    const io = path.currentIo();
    var parent = openEtcParent(etc_dir, relative_path, false) catch |err| switch (err) {
        error.FileNotFound => return .{},
        error.SymLinkLoop, error.NotDir => return .{ .kind = .unknown },
        else => return ctx.fail(mapStoreLockError(err), relative_path, "failed to open /etc parent directory"),
    };
    defer parent.close(io);
    const name = std.fs.path.basename(relative_path);
    const stat = parent.statFile(io, name, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return .{},
        else => return ctx.fail(mapStoreLockError(err), relative_path, "failed to inspect /etc entry"),
    };
    if (stat.kind != .sym_link) return .{ .kind = stat.kind };
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const len = parent.readLink(io, name, &buf) catch |err|
        return ctx.fail(mapStoreLockError(err), relative_path, "failed to read /etc symlink");
    return .{ .kind = .sym_link, .link = try ctx.allocator.dupe(u8, buf[0..len]) };
}

fn readTemplateLink(ctx: *Context, template_root: []const u8, source: []const u8) EtcError![]const u8 {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const len = std.Io.Dir.readLinkAbsolute(path.currentIo(), source, &buf) catch |err|
        return ctx.fail(mapStoreLockError(err), source, "failed to read template symlink");
    const target = buf[0..len];
    if (std.fs.path.isAbsolute(target)) {
        return ctx.fail(EtcError.FileSystem, source, "template symlink target must be relative");
    }
    // etc-defaults is at the same depth in the package as /etc is in the
    // system root. A package-contained relative target can be copied verbatim.
    const store_root = std.fs.path.dirname(template_root) orelse return EtcError.FileSystem;
    const resolved = path_safety.resolveWithinBoundary(ctx.allocator, source, store_root) catch |err|
        return ctx.fail(mapStoreLockError(err), source, "template symlink must stay within the package");
    ctx.allocator.free(resolved.path);
    return ctx.allocator.dupe(u8, target);
}

fn installTemplate(parent: std.Io.Dir, name: []const u8, source: []const u8, link: ?[]const u8) !void {
    const io = path.currentIo();
    if (link) |target| {
        try parent.symLink(io, target, name, .{});
    } else {
        try std.Io.Dir.cwd().copyFile(source, parent, name, io, .{ .replace = false });
    }
}

fn createMissingTemplate(ctx: *Context, etc_dir: []const u8, entry: TemplateEntry) EtcError!bool {
    var parent = openEtcParent(etc_dir, entry.relative_path, true) catch |err| switch (err) {
        error.SymLinkLoop, error.NotDir => return false,
        else => return ctx.fail(mapStoreLockError(err), entry.etc_path, "failed to open /etc parent directory"),
    };
    defer parent.close(path.currentIo());
    installTemplate(parent, std.fs.path.basename(entry.relative_path), entry.source_path, entry.source_link) catch |err| switch (err) {
        error.PathAlreadyExists => return false,
        else => return ctx.fail(mapStoreLockError(err), entry.etc_path, "failed to install /etc default"),
    };
    return true;
}

/// Check if two files have identical contents.
fn filesIdentical(ctx: *Context, path_a: []const u8, path_b: []const u8) EtcError!bool {
    const allocator = ctx.allocator;
    // Read both files
    const content_a = std.Io.Dir.readFileAlloc(std.Io.Dir.cwd(), path.currentIo(), path_a, allocator, .limited(10 * 1024 * 1024)) catch |err| {
        ctx.setDiagnosticContext(path_a, "failed to read /etc template");
        return switch (err) {
            error.FileNotFound => EtcError.FileSystem,
            error.AccessDenied => EtcError.PermissionDenied,
            error.OutOfMemory => EtcError.OutOfMemory,
            else => EtcError.FileSystem,
        };
    };
    defer allocator.free(content_a);

    const content_b = std.Io.Dir.readFileAlloc(std.Io.Dir.cwd(), path.currentIo(), path_b, allocator, .limited(10 * 1024 * 1024)) catch |err| {
        ctx.setDiagnosticContext(path_b, "failed to read /etc template");
        return switch (err) {
            error.FileNotFound => EtcError.FileSystem,
            error.AccessDenied => EtcError.PermissionDenied,
            error.OutOfMemory => EtcError.OutOfMemory,
            else => EtcError.FileSystem,
        };
    };
    defer allocator.free(content_b);

    return std.mem.eql(u8, content_a, content_b);
}

// Tests

// Spec #13: Identical content detection
test "filesIdentical returns true for same content" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const allocator = test_env.ctx.allocator;

    const file_a = try std.fs.path.join(allocator, &.{ test_env.path, "a.txt" });
    defer allocator.free(file_a);
    const file_b = try std.fs.path.join(allocator, &.{ test_env.path, "b.txt" });
    defer allocator.free(file_b);

    // Write same content to both
    var fa = try std.Io.Dir.createFileAbsolute(path.currentIo(), file_a, .{});
    try fa.writeStreamingAll(path.currentIo(), "hello world");
    fa.close(path.currentIo());

    var fb = try std.Io.Dir.createFileAbsolute(path.currentIo(), file_b, .{});
    try fb.writeStreamingAll(path.currentIo(), "hello world");
    fb.close(path.currentIo());

    try std.testing.expect(try filesIdentical(&test_env.ctx, file_a, file_b));
}

// Spec #13: Different content detection
test "filesIdentical returns false for different content" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const allocator = test_env.ctx.allocator;

    const file_a = try std.fs.path.join(allocator, &.{ test_env.path, "a.txt" });
    defer allocator.free(file_a);
    const file_b = try std.fs.path.join(allocator, &.{ test_env.path, "b.txt" });
    defer allocator.free(file_b);

    var fa = try std.Io.Dir.createFileAbsolute(path.currentIo(), file_a, .{});
    try fa.writeStreamingAll(path.currentIo(), "hello");
    fa.close(path.currentIo());

    var fb = try std.Io.Dir.createFileAbsolute(path.currentIo(), file_b, .{});
    try fb.writeStreamingAll(path.currentIo(), "world");
    fb.close(path.currentIo());

    try std.testing.expect(!try filesIdentical(&test_env.ctx, file_a, file_b));
}

// Spec #13: Missing destination → copy template to /etc
test "processTemplates copies missing file" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const allocator = test_env.ctx.allocator;

    // Create store path with template
    const store_path = try std.fs.path.join(allocator, &.{ test_env.path, "store", "abc-pkg-1.0" });
    defer allocator.free(store_path);

    const template_dir = try std.fs.path.join(allocator, &.{ store_path, "etc-defaults", "myapp" });
    defer allocator.free(template_dir);
    var template_dir_handle = try path.makePathAndOpenDir(template_dir);
    template_dir_handle.close(path.currentIo());

    const template_file = try std.fs.path.join(allocator, &.{ template_dir, "config.conf" });
    defer allocator.free(template_file);
    var tf = try std.Io.Dir.createFileAbsolute(path.currentIo(), template_file, .{});
    try tf.writeStreamingAll(path.currentIo(), "default config");
    tf.close(path.currentIo());

    // Create etc directory
    const etc_dir = try std.fs.path.join(allocator, &.{ test_env.path, "etc" });
    defer allocator.free(etc_dir);
    var etc_dir_handle = try path.makePathAndOpenDir(etc_dir);
    etc_dir_handle.close(path.currentIo());

    // Create manifest with this package
    var manifest = generation.GenerationManifest.init(allocator, 1);
    defer manifest.deinit();
    try manifest.addPackage("pkg", "1.0", 1, "x86_64", store_path, "abc123");

    // Process templates
    var result = try processTemplates(&test_env.ctx, &manifest, etc_dir);
    defer result.deinit();

    try std.testing.expectEqual(@as(usize, 1), result.copied);
    try std.testing.expectEqual(@as(usize, 0), result.skipped);
    try std.testing.expectEqual(@as(usize, 0), result.differing);

    // Verify file was copied
    const dest_file = try std.fs.path.join(allocator, &.{ etc_dir, "myapp", "config.conf" });
    defer allocator.free(dest_file);

    const content = try std.Io.Dir.readFileAlloc(std.Io.Dir.cwd(), path.currentIo(), dest_file, allocator, .limited(1024));
    defer allocator.free(content);
    try std.testing.expectEqualStrings("default config", content);
}

// Spec #13: Identical destination → do nothing
test "processTemplates skips identical file" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const allocator = test_env.ctx.allocator;

    // Create store path with template
    const store_path = try std.fs.path.join(allocator, &.{ test_env.path, "store", "abc-pkg-1.0" });
    defer allocator.free(store_path);

    const template_dir = try std.fs.path.join(allocator, &.{ store_path, "etc-defaults" });
    defer allocator.free(template_dir);
    var template_dir_handle = try path.makePathAndOpenDir(template_dir);
    template_dir_handle.close(path.currentIo());

    const template_file = try std.fs.path.join(allocator, &.{ template_dir, "config.conf" });
    defer allocator.free(template_file);
    var tf = try std.Io.Dir.createFileAbsolute(path.currentIo(), template_file, .{});
    try tf.writeStreamingAll(path.currentIo(), "same content");
    tf.close(path.currentIo());

    // Create etc with identical file
    const etc_dir = try std.fs.path.join(allocator, &.{ test_env.path, "etc" });
    defer allocator.free(etc_dir);
    var etc_dir_handle = try path.makePathAndOpenDir(etc_dir);
    etc_dir_handle.close(path.currentIo());

    const etc_file = try std.fs.path.join(allocator, &.{ etc_dir, "config.conf" });
    defer allocator.free(etc_file);
    var ef = try std.Io.Dir.createFileAbsolute(path.currentIo(), etc_file, .{});
    try ef.writeStreamingAll(path.currentIo(), "same content");
    ef.close(path.currentIo());

    // Create manifest
    var manifest = generation.GenerationManifest.init(allocator, 1);
    defer manifest.deinit();
    try manifest.addPackage("pkg", "1.0", 1, "x86_64", store_path, "abc123");

    // Process templates
    var result = try processTemplates(&test_env.ctx, &manifest, etc_dir);
    defer result.deinit();

    try std.testing.expectEqual(@as(usize, 0), result.copied);
    try std.testing.expectEqual(@as(usize, 1), result.skipped);
    try std.testing.expectEqual(@as(usize, 0), result.differing);
}

// Spec #13: Different destination → report drift without overwriting /etc
test "processTemplates reports differing file without writing .new" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const allocator = test_env.ctx.allocator;

    // Create store path with template
    const store_path = try std.fs.path.join(allocator, &.{ test_env.path, "store", "abc-pkg-1.0" });
    defer allocator.free(store_path);

    const template_dir = try std.fs.path.join(allocator, &.{ store_path, "etc-defaults" });
    defer allocator.free(template_dir);
    var template_dir_handle = try path.makePathAndOpenDir(template_dir);
    template_dir_handle.close(path.currentIo());

    const template_file = try std.fs.path.join(allocator, &.{ template_dir, "config.conf" });
    defer allocator.free(template_file);
    var tf = try std.Io.Dir.createFileAbsolute(path.currentIo(), template_file, .{});
    try tf.writeStreamingAll(path.currentIo(), "new default");
    tf.close(path.currentIo());

    // Create etc with different file
    const etc_dir = try std.fs.path.join(allocator, &.{ test_env.path, "etc" });
    defer allocator.free(etc_dir);
    var etc_dir_handle = try path.makePathAndOpenDir(etc_dir);
    etc_dir_handle.close(path.currentIo());

    const etc_file = try std.fs.path.join(allocator, &.{ etc_dir, "config.conf" });
    defer allocator.free(etc_file);
    var ef = try std.Io.Dir.createFileAbsolute(path.currentIo(), etc_file, .{});
    try ef.writeStreamingAll(path.currentIo(), "user customized");
    ef.close(path.currentIo());

    // Create manifest
    var manifest = generation.GenerationManifest.init(allocator, 1);
    defer manifest.deinit();
    try manifest.addPackage("pkg", "1.0", 1, "x86_64", store_path, "abc123");

    // Process templates
    var result = try processTemplates(&test_env.ctx, &manifest, etc_dir);
    defer result.deinit();

    try std.testing.expectEqual(@as(usize, 0), result.copied);
    try std.testing.expectEqual(@as(usize, 0), result.skipped);
    try std.testing.expectEqual(@as(usize, 1), result.differing);

    // Verify original unchanged
    const orig_content = try std.Io.Dir.readFileAlloc(std.Io.Dir.cwd(), path.currentIo(), etc_file, allocator, .limited(1024));
    defer allocator.free(orig_content);
    try std.testing.expectEqualStrings("user customized", orig_content);

    const new_file = try std.fs.path.join(allocator, &.{ etc_dir, "config.conf.new" });
    defer allocator.free(new_file);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.accessAbsolute(path.currentIo(), new_file, .{}));
}

// Spec #13: Duplicate template paths from two packages = hard error
test "processTemplates detects duplicate template paths" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const allocator = test_env.ctx.allocator;

    // Create two packages with same template path
    const store_path1 = try std.fs.path.join(allocator, &.{ test_env.path, "store", "abc-pkg1-1.0" });
    defer allocator.free(store_path1);
    const template_dir1 = try std.fs.path.join(allocator, &.{ store_path1, "etc-defaults" });
    defer allocator.free(template_dir1);
    var template_dir1_handle = try path.makePathAndOpenDir(template_dir1);
    template_dir1_handle.close(path.currentIo());
    const template_file1 = try std.fs.path.join(allocator, &.{ template_dir1, "shared.conf" });
    defer allocator.free(template_file1);
    var tf1 = try std.Io.Dir.createFileAbsolute(path.currentIo(), template_file1, .{});
    try tf1.writeStreamingAll(path.currentIo(), "from pkg1");
    tf1.close(path.currentIo());

    const store_path2 = try std.fs.path.join(allocator, &.{ test_env.path, "store", "def-pkg2-1.0" });
    defer allocator.free(store_path2);
    const template_dir2 = try std.fs.path.join(allocator, &.{ store_path2, "etc-defaults" });
    defer allocator.free(template_dir2);
    var template_dir2_handle = try path.makePathAndOpenDir(template_dir2);
    template_dir2_handle.close(path.currentIo());
    const template_file2 = try std.fs.path.join(allocator, &.{ template_dir2, "shared.conf" });
    defer allocator.free(template_file2);
    var tf2 = try std.Io.Dir.createFileAbsolute(path.currentIo(), template_file2, .{});
    try tf2.writeStreamingAll(path.currentIo(), "from pkg2");
    tf2.close(path.currentIo());

    // Create etc directory
    const etc_dir = try std.fs.path.join(allocator, &.{ test_env.path, "etc" });
    defer allocator.free(etc_dir);
    var etc_dir_handle = try path.makePathAndOpenDir(etc_dir);
    etc_dir_handle.close(path.currentIo());

    // Create manifest with both packages
    var manifest = generation.GenerationManifest.init(allocator, 1);
    defer manifest.deinit();
    try manifest.addPackage("pkg1", "1.0", 1, "x86_64", store_path1, "abc123");
    try manifest.addPackage("pkg2", "1.0", 1, "x86_64", store_path2, "def456");

    // Process templates should fail with DuplicateTemplate
    const result = processTemplates(&test_env.ctx, &manifest, etc_dir);
    try std.testing.expectError(EtcError.DuplicateTemplate, result);

    try std.Io.Dir.deleteFileAbsolute(path.currentIo(), template_file2);
    try std.Io.Dir.cwd().symLink(path.currentIo(), "other.conf", template_file2, .{});
    try std.testing.expectError(EtcError.DuplicateTemplate, processTemplates(&test_env.ctx, &manifest, etc_dir));
}

test "system activation seeds symlink defaults without taking ownership of /etc" {
    const th = @import("test_helpers.zig");
    var env = try th.createTestEnv();
    defer {
        env.cleanup();
        std.testing.allocator.destroy(env);
    }
    const allocator = env.ctx.allocator;
    const io = path.currentIo();
    var root = try path.openExistingDir(env.path);
    defer root.close(io);
    try root.createDirPath(io, "package/etc-defaults/ssl");
    try root.createDirPath(io, "package/usr/share");
    try root.createDirPath(io, "usr/share");
    try root.createDirPath(io, "etc/ssl");
    const target = "../../usr/share/bundle.pem";
    try root.symLink(io, target, "package/etc-defaults/ssl/cert.pem", .{});
    try root.symLink(io, target, "package/etc-defaults/ssl/occupied.pem", .{});
    try root.writeFile(io, .{ .sub_path = "package/etc-defaults/ssl/regular.pem", .data = "default" });
    try root.writeFile(io, .{ .sub_path = "package/usr/share/bundle.pem", .data = "packaged" });
    try root.writeFile(io, .{ .sub_path = "usr/share/bundle.pem", .data = "projected" });
    try root.writeFile(io, .{ .sub_path = "etc/ssl/occupied.pem", .data = "custom" });
    try root.symLink(io, "missing.pem", "etc/ssl/regular.pem", .{});

    const store = try std.fs.path.join(allocator, &.{ env.path, "package" });
    defer allocator.free(store);
    const etc_dir = try std.fs.path.join(allocator, &.{ env.path, "etc" });
    defer allocator.free(etc_dir);
    var manifest = generation.GenerationManifest.init(allocator, 1);
    defer manifest.deinit();
    try manifest.addPackage("sample", "1", 1, "x86_64", store, "unused");

    var initial = try processTemplates(&env.ctx, &manifest, etc_dir);
    defer initial.deinit();
    try std.testing.expectEqual(@as(usize, 1), initial.copied);
    try std.testing.expectEqual(@as(usize, 2), initial.differing);
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    try std.testing.expectEqualStrings(target, buf[0..try root.readLink(io, "etc/ssl/cert.pem", &buf)]);
    const content = try root.readFileAlloc(io, "etc/ssl/cert.pem", allocator, .limited(1024));
    defer allocator.free(content);
    try std.testing.expectEqualStrings("projected", content);
    try std.testing.expectEqualStrings("missing.pem", buf[0..try root.readLink(io, "etc/ssl/regular.pem", &buf)]);
    const custom = try root.readFileAlloc(io, "etc/ssl/occupied.pem", allocator, .limited(1024));
    defer allocator.free(custom);
    try std.testing.expectEqualStrings("custom", custom);

    // Roll back a failed activation's newly created link, then retry.
    try rollbackCreatedFiles(&env.ctx, etc_dir, &initial);
    try std.testing.expectError(error.FileNotFound, root.readLink(io, "etc/ssl/cert.pem", &buf));
    var retry = try processTemplates(&env.ctx, &manifest, etc_dir);
    defer retry.deinit();
    try std.testing.expectEqual(@as(usize, 1), retry.copied);
    var unchanged = try processTemplates(&env.ctx, &manifest, etc_dir);
    defer unchanged.deinit();
    try std.testing.expectEqual(@as(usize, 1), unchanged.skipped);

    try root.deleteFile(io, "etc/ssl/cert.pem");
    try root.symLink(io, "admin-missing.pem", "etc/ssl/cert.pem", .{});
    var overridden = try processTemplates(&env.ctx, &manifest, etc_dir);
    defer overridden.deinit();
    try std.testing.expectEqual(@as(usize, 0), overridden.copied);
    try std.testing.expectEqualStrings("admin-missing.pem", buf[0..try root.readLink(io, "etc/ssl/cert.pem", &buf)]);
    try applyTemplateLocked(&env.ctx, etc_dir, "ssl/cert.pem", "", target);
    try std.testing.expectEqualStrings("admin-missing.pem", buf[0..try root.readLink(io, "etc/ssl/cert.pem.old", &buf)]);
    try std.testing.expectEqualStrings(target, buf[0..try root.readLink(io, "etc/ssl/cert.pem", &buf)]);

    // A removed link is recreated only when its owning package is active.
    try root.deleteFile(io, "etc/ssl/cert.pem");
    var empty_manifest = generation.GenerationManifest.init(allocator, 2);
    defer empty_manifest.deinit();
    var uninstalled = try processTemplates(&env.ctx, &empty_manifest, etc_dir);
    defer uninstalled.deinit();
    try std.testing.expectEqual(@as(usize, 0), uninstalled.copied);
    try std.testing.expectError(error.FileNotFound, root.readLink(io, "etc/ssl/cert.pem", &buf));
    var restored = try processTemplates(&env.ctx, &manifest, etc_dir);
    defer restored.deinit();
    try std.testing.expectEqual(@as(usize, 1), restored.copied);

    // Do not create links or files through a symlink in a live parent.
    try root.rename("etc/ssl", root, "etc/original-ssl", io);
    try root.createDir(io, "outside", .default_dir);
    try root.symLink(io, "../outside", "etc/ssl", .{});
    var blocked = try processTemplates(&env.ctx, &manifest, etc_dir);
    defer blocked.deinit();
    try std.testing.expectEqual(@as(usize, 0), blocked.copied);
    try std.testing.expectEqual(@as(usize, 3), blocked.differing);
    try std.testing.expectError(error.FileNotFound, root.statFile(io, "outside/cert.pem", .{ .follow_symlinks = false }));

    try root.symLink(io, "../../../outside", "package/etc-defaults/ssl/bad.pem", .{});
    try std.testing.expectError(error.FileSystem, processTemplates(&env.ctx, &manifest, etc_dir));
}

test "applyTemplate backs up and replaces" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const allocator = test_env.ctx.allocator;

    // Create original and template files
    const original = try std.fs.path.join(allocator, &.{ test_env.path, "config.conf" });
    defer allocator.free(original);
    var fo = try std.Io.Dir.createFileAbsolute(path.currentIo(), original, .{});
    try fo.writeStreamingAll(path.currentIo(), "original content");
    fo.close(path.currentIo());

    const new_file = try std.fs.path.join(allocator, &.{ test_env.path, "template.conf" });
    defer allocator.free(new_file);
    var fn_ = try std.Io.Dir.createFileAbsolute(path.currentIo(), new_file, .{});
    try fn_.writeStreamingAll(path.currentIo(), "new content");
    fn_.close(path.currentIo());

    // Apply
    try applyTemplateLocked(&test_env.ctx, test_env.path, "config.conf", new_file, null);

    // Verify original now has new content
    const content = try std.Io.Dir.readFileAlloc(std.Io.Dir.cwd(), path.currentIo(), original, allocator, .limited(1024));
    defer allocator.free(content);
    try std.testing.expectEqualStrings("new content", content);

    // Verify .old has original content
    const old_file = try std.fs.path.join(allocator, &.{ test_env.path, "config.conf.old" });
    defer allocator.free(old_file);
    const old_content = try std.Io.Dir.readFileAlloc(std.Io.Dir.cwd(), path.currentIo(), old_file, allocator, .limited(1024));
    defer allocator.free(old_content);
    try std.testing.expectEqualStrings("original content", old_content);

    const template_content = try std.Io.Dir.readFileAlloc(std.Io.Dir.cwd(), path.currentIo(), new_file, allocator, .limited(1024));
    defer allocator.free(template_content);
    try std.testing.expectEqualStrings("new content", template_content);
}

// Spec #13: etc-defaults never overwrites /etc
test "processTemplates never overwrites existing /etc files" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const allocator = test_env.ctx.allocator;

    // Create a package store path with etc-defaults containing a config file
    const store_path = try std.fs.path.join(allocator, &.{ test_env.path, "store", "abc-myapp-2.0" });
    defer allocator.free(store_path);

    const template_dir = try std.fs.path.join(allocator, &.{ store_path, "etc-defaults", "myapp" });
    defer allocator.free(template_dir);
    var template_dir_handle = try path.makePathAndOpenDir(template_dir);
    template_dir_handle.close(path.currentIo());

    const template_file = try std.fs.path.join(allocator, &.{ template_dir, "app.conf" });
    defer allocator.free(template_file);
    {
        var tf = try std.Io.Dir.createFileAbsolute(path.currentIo(), template_file, .{});
        try tf.writeStreamingAll(path.currentIo(), "# new upstream default\nport = 9090\n");
        tf.close(path.currentIo());
    }

    // Create /etc with an existing user-customized file at the same relative path
    const etc_dir = try std.fs.path.join(allocator, &.{ test_env.path, "etc" });
    defer allocator.free(etc_dir);

    const etc_app_dir = try std.fs.path.join(allocator, &.{ etc_dir, "myapp" });
    defer allocator.free(etc_app_dir);
    var etc_app_dir_handle = try path.makePathAndOpenDir(etc_app_dir);
    etc_app_dir_handle.close(path.currentIo());

    const etc_file = try std.fs.path.join(allocator, &.{ etc_app_dir, "app.conf" });
    defer allocator.free(etc_file);
    {
        var ef = try std.Io.Dir.createFileAbsolute(path.currentIo(), etc_file, .{});
        try ef.writeStreamingAll(path.currentIo(), "# user customized\nport = 8080\n");
        ef.close(path.currentIo());
    }

    // Build a generation manifest referencing this package
    var gen_manifest = generation.GenerationManifest.init(allocator, 1);
    defer gen_manifest.deinit();
    try gen_manifest.addPackage("myapp", "2.0", 1, "x86_64", store_path, "abc123");

    // Process templates (this is what activateFull calls internally)
    var result = try processTemplates(&test_env.ctx, &gen_manifest, etc_dir);
    defer result.deinit();

    // Verify: existing /etc file was NOT overwritten
    const etc_content = try std.Io.Dir.readFileAlloc(std.Io.Dir.cwd(), path.currentIo(), etc_file, allocator, .limited(4096));
    defer allocator.free(etc_content);
    try std.testing.expectEqualStrings("# user customized\nport = 8080\n", etc_content);

    // Verify no eager .new file was created
    const new_file = try std.fs.path.join(allocator, &.{ etc_app_dir, "app.conf.new" });
    defer allocator.free(new_file);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.accessAbsolute(path.currentIo(), new_file, .{}));

    // Verify counts: 0 copied, 0 skipped, 1 differing file
    try std.testing.expectEqual(@as(usize, 0), result.copied);
    try std.testing.expectEqual(@as(usize, 0), result.skipped);
    try std.testing.expectEqual(@as(usize, 1), result.differing);
}

test "collectStatus reports differing and missing files" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const allocator = test_env.ctx.allocator;

    const store_path = try std.fs.path.join(allocator, &.{ test_env.path, "store", "abc-pkg-1.0" });
    defer allocator.free(store_path);
    const template_dir = try std.fs.path.join(allocator, &.{ store_path, "etc-defaults", "myapp" });
    defer allocator.free(template_dir);
    var template_dir_handle = try path.makePathAndOpenDir(template_dir);
    template_dir_handle.close(path.currentIo());

    const changed_file = try std.fs.path.join(allocator, &.{ template_dir, "changed.conf" });
    defer allocator.free(changed_file);
    {
        var f = try std.Io.Dir.createFileAbsolute(path.currentIo(), changed_file, .{});
        try f.writeStreamingAll(path.currentIo(), "default changed");
        f.close(path.currentIo());
    }

    const missing_file = try std.fs.path.join(allocator, &.{ template_dir, "missing.conf" });
    defer allocator.free(missing_file);
    {
        var f = try std.Io.Dir.createFileAbsolute(path.currentIo(), missing_file, .{});
        try f.writeStreamingAll(path.currentIo(), "default missing");
        f.close(path.currentIo());
    }

    const same_file = try std.fs.path.join(allocator, &.{ template_dir, "same.conf" });
    defer allocator.free(same_file);
    {
        var f = try std.Io.Dir.createFileAbsolute(path.currentIo(), same_file, .{});
        try f.writeStreamingAll(path.currentIo(), "default same");
        f.close(path.currentIo());
    }

    const etc_dir = try std.fs.path.join(allocator, &.{ test_env.path, "etc" });
    defer allocator.free(etc_dir);
    const etc_app_dir = try std.fs.path.join(allocator, &.{ etc_dir, "myapp" });
    defer allocator.free(etc_app_dir);
    var etc_app_dir_handle = try path.makePathAndOpenDir(etc_app_dir);
    etc_app_dir_handle.close(path.currentIo());

    const etc_changed = try std.fs.path.join(allocator, &.{ etc_app_dir, "changed.conf" });
    defer allocator.free(etc_changed);
    {
        var f = try std.Io.Dir.createFileAbsolute(path.currentIo(), etc_changed, .{});
        try f.writeStreamingAll(path.currentIo(), "user changed");
        f.close(path.currentIo());
    }

    const etc_same = try std.fs.path.join(allocator, &.{ etc_app_dir, "same.conf" });
    defer allocator.free(etc_same);
    {
        var f = try std.Io.Dir.createFileAbsolute(path.currentIo(), etc_same, .{});
        try f.writeStreamingAll(path.currentIo(), "default same");
        f.close(path.currentIo());
    }

    var manifest = generation.GenerationManifest.init(allocator, 1);
    defer manifest.deinit();
    try manifest.addPackage("pkg", "1.0", 1, "x86_64", store_path, "abc123");

    var status = try collectStatus(&test_env.ctx, &manifest, etc_dir);
    defer status.deinit();

    try std.testing.expectEqual(@as(usize, 1), status.differing);
    try std.testing.expectEqual(@as(usize, 1), status.missing);
    try std.testing.expectEqual(@as(usize, 1), status.identical);
    try std.testing.expectEqual(@as(usize, 3), status.entries.items.len);
    const expected_first = try std.fs.path.join(allocator, &.{ etc_app_dir, "changed.conf" });
    defer allocator.free(expected_first);
    try std.testing.expectEqualStrings(expected_first, status.entries.items[0].etc_path);
}

test "an active system generation that cannot be read is explained" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }
    const ctx = &test_env.ctx;
    const io = path.currentIo();
    try test_env.tmp.dir.createDirPath(io, "mere/profiles/system/gen-1");
    try test_env.tmp.dir.symLink(io, "gen-1", "mere/profiles/system/current", .{});
    try std.testing.expectError(ActiveStatusError.FileSystem, collectActiveStatus(ctx));
    try errors.expectExplained(ctx, error.FileSystem, .{ .subject = "system/gen-1", .details = "GenerationNotFound" });

    ctx.resetDiagnostics();
    try test_env.tmp.dir.deleteFile(io, "mere/profiles/system/current");
    try test_env.tmp.dir.writeFile(io, .{ .sub_path = "mere/profiles/system/current", .data = "a file" });
    try std.testing.expectError(ActiveStatusError.FileSystem, collectActiveStatus(ctx));
    try errors.expectExplained(ctx, error.FileSystem, .{ .subject = "profiles/system", .details = "active generation" });
}
