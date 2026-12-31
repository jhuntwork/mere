const std = @import("std");
const errors = @import("errors.zig");
const repeat = @import("repeat.zig").repeat;
const package = @import("package.zig");
const mere = @import("mere.zig");
const Context = mere.Context;
const Repository = @import("repository.zig").Repository;
const archive = @import("archive.zig");
const download = @import("download.zig");
const extract = @import("extract.zig");
const path = @import("path.zig");
const repodb = @import("repodb.zig");
const c = repodb.c;
const sign = @import("sign.zig");
const repocache_mod = @import("repocache.zig");
const repo_sync = @import("repo_sync.zig");
const SyncPolicy = repo_sync.SyncPolicy;
const RepoCache = repocache_mod.RepoCache;
const config_mod = @import("config.zig");
const repo_sources = @import("repo_sources.zig");
const hash = @import("hash.zig");
const resolver = @import("resolver.zig");
const store = @import("store.zig");
const manifest = @import("manifest.zig");
const projection_index = @import("projection_index.zig");
const path_safety = @import("path_safety.zig");
const profile = @import("profile.zig");
const profile_layout = @import("profile_layout.zig");
const generation = @import("generation.zig");
const change_plan = @import("plan.zig");
const activation = @import("activation.zig");
const gcroots = @import("gcroots.zig");
const scratch = @import("scratch.zig");
const version_mod = @import("version.zig");
const fault_injection = @import("fault_injection.zig");
const publish = @import("publish.zig");
const version_constraint = @import("version_constraint.zig");
const ui = mere.ui;
const emit = ui.emit;

const InstallRootRequirement = struct {
    name: []const u8,
    constraint_expr: ?[]const u8 = null,
    content_hash: ?[]const u8 = null,
    requested: bool = true,
    intent_constraint: ?[]const u8 = null,

    fn deinit(self: *InstallRootRequirement, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        if (self.constraint_expr) |expr| allocator.free(expr);
        if (self.content_hash) |h| allocator.free(h);
        if (self.intent_constraint) |expr| allocator.free(expr);
    }
};

pub const InstallCommandOutcome = enum {
    completed,
    store_only_system_activation_deferred,
};

const InstallTargetBehavior = enum {
    store_only_requested,
    store_only_system_deferred,
    activate_profile,
};

fn emitGenerationStatus(
    ctx: *Context,
    action: []const u8,
    gen_num: usize,
    profile_name: ?[]const u8,
    phase: ui.Phase,
) void {
    var gen_buf: ui.DecimalBuffer = undefined;
    const gen_text = ui.decimal(&gen_buf, gen_num);
    if (profile_name) |prof_name| {
        const segments = [_]mere.ui.Segment{
            .{ .text = "generation ", .kind = .normal },
            .{ .text = action, .kind = .success },
            .{ .text = ": ", .kind = .normal },
            .{ .text = gen_text, .kind = .detail },
            .{ .text = " in profile '", .kind = .normal },
            .{ .text = prof_name, .kind = .detail },
            .{ .text = "'", .kind = .normal },
        };
        emit.resultSegments(ctx, phase, &segments);
        return;
    }

    const segments = [_]mere.ui.Segment{
        .{ .text = "generation ", .kind = .normal },
        .{ .text = action, .kind = .success },
        .{ .text = ": ", .kind = .normal },
        .{ .text = gen_text, .kind = .detail },
    };
    emit.resultSegments(ctx, phase, &segments);
}

fn determineInstallTargetBehavior(
    profile_name: ?[]const u8,
    target_profile_path: ?[]const u8,
    privileged: bool,
) InstallTargetBehavior {
    if (target_profile_path != null) return .activate_profile;
    if (profile_name) |prof_name| {
        if (std.mem.eql(u8, prof_name, "system") and !privileged) {
            return .store_only_system_deferred;
        }
        return .activate_profile;
    }
    return .store_only_requested;
}

/// Find all packages that transitively depend on `target_name` by walking
/// reverse dependency edges. Returns the set of ancestor package names.
///
/// Running out of memory is reported. Dropping an edge or a visited package
/// would return a smaller set than the truth, and `uninstall --cascade` would
/// then leave a package installed whose dependency was just removed.
fn findTransitiveDependents(
    allocator: std.mem.Allocator,
    sorted: []const resolver.ResolvedPackage,
    target_name: []const u8,
) error{OutOfMemory}!std.StringHashMap(void) {
    // Build reverse map: package name -> list of packages that depend on it
    var rdeps = std.StringHashMap(std.ArrayList([]const u8)).init(allocator);
    defer {
        var it = rdeps.valueIterator();
        while (it.next()) |list| list.deinit(allocator);
        rdeps.deinit();
    }

    for (sorted) |resolved| {
        const pkg_name = resolved.pkg.name orelse continue;
        for (resolved.dependency_names) |dep_name| {
            var entry = try rdeps.getOrPut(dep_name);
            if (!entry.found_existing) entry.value_ptr.* = .empty;
            try entry.value_ptr.append(allocator, pkg_name);
        }
    }

    // BFS upward from target
    var result = std.StringHashMap(void).init(allocator);
    errdefer result.deinit();
    var queue: std.ArrayList([]const u8) = .empty;
    defer queue.deinit(allocator);
    try queue.append(allocator, target_name);

    while (queue.items.len > 0) {
        const name = queue.orderedRemove(0);
        if (rdeps.get(name)) |parents| {
            for (parents.items) |parent| {
                if (!result.contains(parent)) {
                    try result.put(parent, {});
                    try queue.append(allocator, parent);
                }
            }
        }
    }

    return result;
}

fn profileMatchesResolution(ctx: *Context, profile_name: []const u8, sorted: []const resolver.ResolvedPackage) bool {
    const profile_dir = getProfileDir(ctx, profile_name) catch return false;
    defer ctx.allocator.free(profile_dir);

    const prior_record = ctx.diagnostic_context;
    const current = (loadCurrentManifest(ctx, profile_name, profile_dir) catch |err| {
        ctx.debug("cannot compare with the current state of profile {s}: {s}", .{ profile_name, ctx.reasonFor(err) });
        ctx.diagnostic_context = prior_record;
        return false;
    }) orelse return false;
    defer {
        var m = current;
        m.deinit();
    }

    if (current.packages.items.len != sorted.len) return false;

    var current_by_hash = std.StringHashMap(generation.PackageEntry).init(ctx.allocator);
    defer current_by_hash.deinit();
    for (current.packages.items) |pkg| {
        current_by_hash.put(pkg.content_hash, pkg) catch return false;
    }

    for (sorted) |resolved| {
        const current_pkg = current_by_hash.get(resolved.pkg.content_hash) orelse return false;
        if (current_pkg.requested != resolved.requested) return false;
        if (!optionalStringEqual(current_pkg.constraint_expr, resolved.constraint_expr)) return false;
    }

    return true;
}

fn optionalStringEqual(left: ?[]const u8, right: ?[]const u8) bool {
    if (left == null or right == null) return left == null and right == null;
    return std.mem.eql(u8, left.?, right.?);
}

fn loadProfileState(ctx: *Context, profile_name: []const u8) !?generation.GenerationManifest {
    const profile_dir = try getProfileDir(ctx, profile_name);
    defer ctx.allocator.free(profile_dir);
    return loadCurrentManifest(ctx, profile_name, profile_dir);
}

fn manifestsEqual(left: ?*const generation.GenerationManifest, right: ?*const generation.GenerationManifest) bool {
    if (left == null or right == null) return left == null and right == null;
    const a = left.?;
    const b = right.?;
    if (a.schema_version != b.schema_version or
        a.generation != b.generation or
        a.created_at != b.created_at or
        a.parent_generation != b.parent_generation or
        !optionalStringEqual(a.notes, b.notes) or
        !optionalStringEqual(a.selected_profile, b.selected_profile) or
        !optionalStringEqual(a.tool_version, b.tool_version) or
        a.packages.items.len != b.packages.items.len) return false;

    for (a.packages.items, b.packages.items) |left_pkg, right_pkg| {
        if (!std.mem.eql(u8, left_pkg.name, right_pkg.name) or
            !std.mem.eql(u8, left_pkg.version, right_pkg.version) or
            left_pkg.release != right_pkg.release or
            !std.mem.eql(u8, left_pkg.arch, right_pkg.arch) or
            !std.mem.eql(u8, left_pkg.store_path, right_pkg.store_path) or
            !std.mem.eql(u8, left_pkg.content_hash, right_pkg.content_hash) or
            left_pkg.requested != right_pkg.requested or
            !optionalStringEqual(left_pkg.constraint_expr, right_pkg.constraint_expr)) return false;
    }
    return true;
}

/// Report what publishing `sorted` as the new state of `profile_name` changes,
/// package by package. Install, upgrade, uninstall and profile apply use this
/// for both a preview and an applied run, so the two cannot describe the same
/// change differently.
fn emitResolutionDiff(
    ctx: *Context,
    profile_name: []const u8,
    sorted: []const resolver.ResolvedPackage,
    phase: ui.Phase,
) void {
    writeResolutionDiff(ctx, profile_name, sorted, phase) catch |err| {
        emit.logFmtSeverity(ctx, phase, .warn, "cannot list the changes to profile {s} ({s})", .{ profile_name, @errorName(err) });
        if (ctx.plan_collector) |collector| collector.incomplete = true;
    };
}

fn writeResolutionDiff(
    ctx: *Context,
    profile_name: []const u8,
    sorted: []const resolver.ResolvedPackage,
    phase: ui.Phase,
) !void {
    const profile_dir = try getProfileDir(ctx, profile_name);
    defer ctx.allocator.free(profile_dir);

    const prior_record = ctx.diagnostic_context;
    var current = (loadCurrentManifest(ctx, profile_name, profile_dir) catch |err| {
        // Listing every package as added would misstate the change.
        emit.logFmtSeverity(ctx, phase, .warn, "cannot read the current state of profile {s} ({s}), so changes are not listed", .{ profile_name, ctx.reasonFor(err) });
        ctx.diagnostic_context = prior_record;
        if (ctx.plan_collector) |collector| collector.incomplete = true;
        return;
    });
    defer if (current) |*m| m.deinit();

    const current_members = try ctx.allocator.alloc(change_plan.Member, if (current) |m| m.packages.items.len else 0);
    defer ctx.allocator.free(current_members);
    if (current) |m| {
        for (m.packages.items, current_members) |pkg, *out| {
            out.* = .{
                .name = pkg.name,
                .version = pkg.version,
                .release = pkg.release,
                .content_hash = pkg.content_hash,
                .requested = pkg.requested,
            };
        }
    }

    var next_members: std.ArrayList(change_plan.Member) = .empty;
    defer next_members.deinit(ctx.allocator);
    for (sorted) |resolved| {
        try next_members.append(ctx.allocator, .{
            .name = resolved.pkg.name orelse continue,
            // Every published package has a version; a placeholder keeps the
            // line readable if one does not.
            .version = resolved.pkg.version orelse "?",
            .release = resolved.pkg.release orelse 0,
            .content_hash = resolved.pkg.content_hash,
            .requested = resolved.requested,
            .dependency_names = resolved.dependency_names,
        });
    }

    var plan = try change_plan.planChange(ctx.allocator, current_members, next_members.items);
    defer plan.deinit();
    try emitPlan(ctx, phase, &plan);
    if (ctx.plan_collector) |collector| try collector.record(profile_name, &plan);
}

/// One line per changed package, in aligned columns: the change, the name,
/// the artifact or the artifacts it moves between, and why a package that was
/// not asked for is involved. Then the count of packages left as they are.
fn emitPlan(ctx: *Context, phase: ui.Phase, plan: *const change_plan.Plan) !void {
    const allocator = ctx.allocator;
    const artifact_texts = try allocator.alloc([]u8, plan.entries.len);
    var built: usize = 0;
    defer {
        for (artifact_texts[0..built]) |text| allocator.free(text);
        allocator.free(artifact_texts);
    }

    var change_width: usize = 0;
    var name_width: usize = 0;
    var artifact_width: usize = 0;
    for (plan.entries) |entry| {
        artifact_texts[built] = try formatPlanArtifacts(allocator, entry);
        built += 1;
        change_width = @max(change_width, entry.change.label().len);
        name_width = @max(name_width, entry.name.len);
        artifact_width = @max(artifact_width, displayWidth(artifact_texts[built - 1]));
    }

    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(allocator);
    for (plan.entries, artifact_texts) |entry, artifact_text| {
        line.clearRetainingCapacity();
        const reason = try formatPlanReason(allocator, entry);
        defer if (reason) |text| allocator.free(text);

        // Segments borrow from `line`, so lay out every piece first.
        const change_label = entry.change.label();
        try line.appendSlice(allocator, change_label);
        try line.appendNTimes(allocator, ' ', change_width - change_label.len + 2);
        const name_start = line.items.len;
        try line.appendSlice(allocator, entry.name);
        const name_end = line.items.len;
        if (reason != null or artifact_text.len > 0) {
            try line.appendNTimes(allocator, ' ', name_width - entry.name.len + 2);
        }
        try line.appendSlice(allocator, artifact_text);
        const artifact_end = line.items.len;
        if (reason) |text| {
            try line.appendNTimes(allocator, ' ', artifact_width - displayWidth(artifact_text) + 2);
            try line.appendSlice(allocator, text);
        }

        const change_kind: mere.ui.SegmentKind = switch (entry.change) {
            .add => .success,
            .remove => .warn,
            .upgrade, .downgrade, .replace => .detail,
        };
        const segments = [_]mere.ui.Segment{
            .{ .text = "  ", .kind = .normal },
            .{ .text = line.items[0..name_start], .kind = change_kind },
            .{ .text = line.items[name_start..name_end], .kind = .normal },
            .{ .text = line.items[name_end..artifact_end], .kind = .detail },
            .{ .text = line.items[artifact_end..], .kind = .normal },
        };
        emit.resultSegments(ctx, phase, &segments);
    }

    if (plan.unchanged > 0) {
        var buf: [48]u8 = undefined;
        const text = try std.mem.print(&buf, "  {d} unchanged", .{plan.unchanged});
        const segments = [_]mere.ui.Segment{
            .{ .text = text, .kind = .normal },
        };
        emit.resultSegments(ctx, phase, &segments);
    }
}

/// "1.0.0-1 → 2.0.0-1" for an upgrade or downgrade; one version otherwise,
/// since a replacement keeps its version and release.
fn formatPlanArtifacts(allocator: std.mem.Allocator, entry: change_plan.Entry) ![]u8 {
    if (entry.old) |old| {
        if (entry.new) |new| {
            if (entry.change == .replace) return allocator.print("{s}-{d}", .{ new.version, new.release });
            return allocator.print("{s}-{d} → {s}-{d}", .{ old.version, old.release, new.version, new.release });
        }
        return allocator.print("{s}-{d}", .{ old.version, old.release });
    }
    const new = entry.new orelse return allocator.dupe(u8, "");
    return allocator.print("{s}-{d}", .{ new.version, new.release });
}

/// Why a package that was not asked for is part of the change, if it is.
fn formatPlanReason(allocator: std.mem.Allocator, entry: change_plan.Entry) !?[]u8 {
    switch (entry.change) {
        .remove => return if (entry.requested) null else try allocator.dupe(u8, "no longer needed"),
        .replace => return try allocator.dupe(u8, "different build of the same version"),
        .add, .upgrade, .downgrade => {
            if (entry.requested or entry.needed_by.len == 0) return null;
            const shown_max = 3;
            var text: std.ArrayList(u8) = .empty;
            errdefer text.deinit(allocator);
            try text.appendSlice(allocator, "needed by ");
            for (entry.needed_by[0..@min(entry.needed_by.len, shown_max)], 0..) |name, i| {
                if (i > 0) try text.appendSlice(allocator, ", ");
                try text.appendSlice(allocator, name);
            }
            if (entry.needed_by.len > shown_max) {
                try text.print(allocator, " and {d} more", .{entry.needed_by.len - shown_max});
            }
            return try text.toOwnedSlice(allocator);
        },
    }
}

/// Columns are counted in code points: names and versions are ASCII, and the
/// arrow is one character wide.
fn displayWidth(text: []const u8) usize {
    return std.unicode.utf8CountCodepoints(text) catch text.len;
}

fn emitNamedDiffLine(ctx: *Context, phase: ui.Phase, label: []const u8, kind: mere.ui.SegmentKind, names: []const []const u8) error{OutOfMemory}!void {
    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(ctx.allocator);
    for (names, 0..) |name, i| {
        if (i > 0) try line.appendSlice(ctx.allocator, ", ");
        try line.appendSlice(ctx.allocator, name);
    }
    const segments = [_]mere.ui.Segment{
        .{ .text = label, .kind = .normal },
        .{ .text = line.items, .kind = kind },
    };
    emit.resultSegments(ctx, phase, &segments);
}

pub const InstallOptions = struct {
    verify_store: bool = false,
    sync_policy: SyncPolicy = .automatic,
    /// Resolve and report the transaction without realizing it: no archive
    /// downloads, store admission, profile or generation publication, or GC
    /// root changes. Repository metadata still follows `sync_policy`.
    dry_run: bool = false,
};

pub fn installPackagesFromConfig(
    ctx: *Context,
    pkg_names: []const []const u8,
    client: download.TransferClient,
    profile_name: ?[]const u8,
    options: InstallOptions,
) !InstallCommandOutcome {
    const verify_store = options.verify_store;
    const sync_policy = options.sync_policy;
    const dry_run = options.dry_run;

    if (pkg_names.len == 0) {
        return ctx.fail(error.InvalidInput, "package", "no package names provided");
    }

    const config = ctx.configuration orelse {
        return ctx.fail(error.InvalidConfig, "configuration", "no configuration loaded");
    };
    try config.validate();

    const phase_name: []const u8 = if (pkg_names.len == 1) pkg_names[0] else "multiple";
    emit.phaseStart(ctx, .install, .{ .name = phase_name });
    errdefer emit.phaseEnd(ctx, .install, false);

    var repocaches = try repo_sources.createCaches(ctx, &config);
    defer {
        for (repocaches.items) |rc| {
            rc.deinit();
            ctx.allocator.destroy(rc);
        }
        repocaches.deinit(ctx.allocator);
    }
    try repo_sources.requireRepositories(ctx, repocaches.items);

    // Build resolver requirements from requested roots
    var input_requirements = try parseInstallRootRequirements(ctx, pkg_names);
    defer deinitInstallRootRequirements(ctx.allocator, &input_requirements);

    var resolver_requirements: []resolver.Requirement = &.{};
    var owned_resolver_requirements: ?[]resolver.Requirement = null;
    defer if (owned_resolver_requirements) |items| ctx.allocator.free(items);
    var preferred_selections_state: ?PreferredSelectionsState = null;
    defer if (preferred_selections_state) |*state| state.deinit();
    var preferred_selections: []const resolver.PreferredSelection = &.{};

    var requested_state: ?RequestedRootsState = null;
    defer if (requested_state) |*state| state.deinit(ctx.allocator);

    const target_behavior = determineInstallTargetBehavior(profile_name, null, store.isPrivileged());

    var initial_profile_state: ?generation.GenerationManifest = null;
    defer if (initial_profile_state) |*state_manifest| state_manifest.deinit();
    if (!dry_run and profile_name != null) {
        initial_profile_state = try loadProfileState(ctx, profile_name.?);
    }
    const expected_profile_state = if (initial_profile_state) |*state_manifest| state_manifest else null;

    if (target_behavior == .activate_profile and profile_name != null) {
        requested_state = try buildRequestedRootsAfterAdd(ctx, profile_name.?, input_requirements.items);
        owned_resolver_requirements = try buildProfileResolverRequirements(
            ctx.allocator,
            input_requirements.items,
            requested_state.?.packages.items,
        );
        resolver_requirements = owned_resolver_requirements.?;
        preferred_selections_state = try loadCurrentGenerationPreferences(ctx, profile_name.?);
        preferred_selections_state.?.setInstallTargets(input_requirements.items);
        preferred_selections = preferred_selections_state.?.selections;
    } else {
        owned_resolver_requirements = try installRequirementsToResolverRequirements(ctx.allocator, input_requirements.items);
        resolver_requirements = owned_resolver_requirements.?;
    }

    // Resolve
    var resolution = try resolveProfile(ctx, repocaches.items, resolver_requirements, preferred_selections, client, sync_policy);
    defer resolution.deinit();
    if (requested_state) |*state| resolution.setRequestedIntent(state.packages.items);

    if (dry_run) {
        try emitInstallPreview(ctx, target_behavior, profile_name, resolution.plan.sorted);
        emit.logLineSeverity(ctx, .install, .info, "dry run: no changes made");
        emit.phaseEnd(ctx, .install, true);
        return commandOutcome(target_behavior);
    }

    // Realize
    const result_behavior = try realizeProfile(ctx, &resolution, client, verify_store, profile_name, null, .install, expected_profile_state);

    emit.phaseEnd(ctx, .install, true);
    return commandOutcome(result_behavior);
}

fn commandOutcome(behavior: InstallTargetBehavior) InstallCommandOutcome {
    return switch (behavior) {
        .store_only_system_deferred => .store_only_system_activation_deferred,
        .store_only_requested, .activate_profile => .completed,
    };
}

/// Report what a real install with the same resolution would change, using
/// only reads. Profile targets get the same diff a real install reports.
/// Store-only targets resolve just the requested packages, so a profile diff
/// would misreport the rest of the profile as removed; they instead report
/// which store objects would be admitted.
fn emitInstallPreview(
    ctx: *Context,
    target_behavior: InstallTargetBehavior,
    profile_name: ?[]const u8,
    sorted: []const resolver.ResolvedPackage,
) !void {
    switch (target_behavior) {
        .activate_profile => if (profile_name) |prof_name| {
            emitResolutionDiff(ctx, prof_name, sorted, .install);
        },
        .store_only_requested, .store_only_system_deferred => {
            try emitStoreAdmissionPreview(ctx, sorted);
            if (target_behavior == .store_only_system_deferred) {
                if (ctx.plan_collector) |collector| collector.activation_deferred = true;
                emit.logLineSeverity(ctx, .install, .warn, "system activation would be deferred: packages would be installed to the store only; rerun as root to activate");
            }
        },
    }
}

fn emitStoreAdmissionPreview(ctx: *Context, sorted: []const resolver.ResolvedPackage) !void {
    var missing: std.ArrayList([]const u8) = .empty;
    defer missing.deinit(ctx.allocator);
    var present: usize = 0;
    for (sorted) |*resolved| {
        const name = resolved.pkg.name orelse continue;
        if (try isResolvedPackageInStore(ctx, resolved)) {
            present += 1;
        } else {
            try missing.append(ctx.allocator, name);
        }
    }
    if (missing.items.len > 0) {
        try emitNamedDiffLine(ctx, .install, "store additions: ", .success, missing.items);
    }
    if (present > 0) {
        var buf: mere.ui.DecimalBuffer = undefined;
        const segments = [_]mere.ui.Segment{
            .{ .text = mere.ui.decimal(&buf, present), .kind = .normal },
            .{ .text = " already in store", .kind = .normal },
        };
        emit.resultSegments(ctx, .install, &segments);
    }
}

fn isResolvedPackageInStore(ctx: *Context, resolved: *const resolver.ResolvedPackage) !bool {
    const name = resolved.pkg.name orelse return false;
    const version = resolved.pkg.version orelse return false;
    const store_path = store.constructStorePath(ctx, resolved.pkg.content_hash, name, version) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.InvalidInput => ctx.fail(error.InvalidInput, name, "the repository lists it with a malformed content hash"),
        else => ctx.failFmt(mapInstallFsError(err), name, "failed to construct store path: {s}", .{@errorName(err)}),
    };
    defer ctx.allocator.free(store_path);
    return storeObjectExists(ctx, store_path);
}

/// Whether an object is in the store. Failing to find out is an error: taken
/// as absent, it would lead to a download and a second admission.
fn storeObjectExists(ctx: *Context, store_path: []const u8) !bool {
    std.Io.Dir.accessAbsolute(path.currentIo(), store_path, .{}) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return ctx.failFmt(mapInstallFsError(err), store_path, "failed to check for the store object: {s}", .{@errorName(err)}),
    };
    return true;
}

/// Realize a profile from profile-file specs exactly as written, for
/// `mere profile apply` and `mere shell` (specification §15.9, §15.12):
/// locked entries select the artifacts they name, the rest resolve to the
/// newest versions their constraints allow, and the profile's current
/// selections are not preferred. The profile's requested packages become the
/// file's, so this does not depend on intent recorded by an earlier build.
/// An unchanged resolution leaves the profile as it is.
pub fn applyProfileSpecs(
    ctx: *Context,
    specs: []const generation.PackageSpec,
    client: download.TransferClient,
    profile_name: []const u8,
) !InstallCommandOutcome {
    if (specs.len == 0) {
        return ctx.fail(error.InvalidInput, "package", "no package specs provided");
    }
    try requireConsistentSpecs(ctx, specs, false);
    const config = ctx.configuration orelse {
        return ctx.fail(error.InvalidConfig, "configuration", "no configuration loaded");
    };
    try config.validate();

    emit.phaseStart(ctx, .install, .{ .name = profile_name });
    errdefer emit.phaseEnd(ctx, .install, false);

    var repocaches = try repo_sources.createCaches(ctx, &config);
    defer {
        for (repocaches.items) |rc| {
            rc.deinit();
            ctx.allocator.destroy(rc);
        }
        repocaches.deinit(ctx.allocator);
    }
    try repo_sources.requireRepositories(ctx, repocaches.items);

    var requirements = try specsToInstallRequirements(ctx.allocator, specs);
    defer deinitInstallRootRequirements(ctx.allocator, &requirements);
    const resolver_requirements = try installRequirementsToResolverRequirements(ctx.allocator, requirements.items);
    defer ctx.allocator.free(resolver_requirements);

    var initial_profile_state = try loadProfileState(ctx, profile_name);
    defer if (initial_profile_state) |*state_manifest| state_manifest.deinit();
    const expected_profile_state = if (initial_profile_state) |*state_manifest| state_manifest else null;

    var resolution = try resolveProfile(ctx, repocaches.items, resolver_requirements, &.{}, client, .automatic);
    defer resolution.deinit();
    resolution.setRequirementIntent(requirements.items);
    const behavior = try realizeProfile(ctx, &resolution, client, false, profile_name, null, .install, expected_profile_state);
    emit.phaseEnd(ctx, .install, true);
    return switch (behavior) {
        .store_only_system_deferred => .store_only_system_activation_deferred,
        .store_only_requested, .activate_profile => .completed,
    };
}

/// Whether an entry's recorded version is one its own constraint excludes:
/// state that no longer matches intent, for example after the constraint
/// was edited by hand. Without a recorded release, the entry is consistent
/// if any release of its version satisfies the constraint.
fn contradictsConstraint(spec: generation.PackageSpec) bool {
    const version = spec.version orelse return false;
    const constraint = spec.constraint_expr orelse return false;
    if (spec.release) |release| {
        return !(version_constraint.matchesConstraintExpr(constraint, version, release) catch return false);
    }
    // Each clause compares the release with at most one number, the one it
    // names, so the set of releases that satisfy the constraint changes only
    // at those numbers: trying both ends, then each named release and its
    // neighbours, finds a satisfying release whenever there is one.
    for ([_]u32{ 0, std.math.maxInt(u32) }) |release| {
        if (version_constraint.matchesConstraintExpr(constraint, version, release) catch return false) return false;
    }
    var clauses = std.mem.splitScalar(u8, constraint, ',');
    while (clauses.next()) |clause| {
        const dash = std.mem.lastIndexOfScalar(u8, clause, '-') orelse continue;
        // Text after a dash that is not a release number is part of the
        // version, so the clause names no release.
        const named = std.fmt.parseInt(u32, std.mem.trim(u8, clause[dash + 1 ..], " \t\r\n"), 10) catch |err| switch (err) {
            error.InvalidCharacter, error.Overflow => continue,
        };
        for ([_]u32{ named, named -| 1, named +| 1 }) |release| {
            if (version_constraint.matchesConstraintExpr(constraint, version, release) catch return false) return false;
        }
    }
    return true;
}

/// Refuse a profile file that contradicts itself. An entry pinned by
/// `version` alone states two intents that disagree, so the user has to
/// change one. A locked entry's version is state that the constraint has
/// moved past: unless `allow_stale_locks`, reproducing it would silently
/// ignore the constraint, and `mere profile lock` resolves it again.
pub fn requireConsistentSpecs(ctx: *Context, specs: []const generation.PackageSpec, allow_stale_locks: bool) !void {
    for (specs) |spec| {
        if (!contradictsConstraint(spec)) continue;
        const locked = spec.content_hash != null;
        if (locked and allow_stale_locks) continue;
        const args = .{ spec.version.?, spec.constraint_expr.? };
        const details = try if (locked)
            ctx.allocator.print("the profile file locks version {s}, which its constraint \"{s}\" does not allow; run `mere profile lock` to resolve it again", args)
        else
            ctx.allocator.print("the profile file pins version {s}, which its constraint \"{s}\" does not allow; change one of them", args);
        defer ctx.allocator.free(details);
        return ctx.fail(error.InvalidInput, spec.name, details);
    }
}

/// How `mere profile lock` reads a file (specification §6, §15.13).
pub const LockMode = enum {
    /// Keep locked entries' state and resolve the rest.
    reproduce,
    /// Ignore state and resolve every requested entry from its intent.
    update,
};

/// Requirements for `.update`: requested entries only. A locked entry's
/// version and hash are state, so only its constraint is intent; an
/// unlocked entry's version is the user's pin and still counts.
fn specsToIntentRequirements(
    allocator: std.mem.Allocator,
    specs: []const generation.PackageSpec,
) !std.ArrayList(InstallRootRequirement) {
    var intent_specs: std.ArrayList(generation.PackageSpec) = .empty;
    defer intent_specs.deinit(allocator);
    for (specs) |spec| {
        if (!spec.requested) continue;
        var intent = spec;
        if (spec.content_hash != null) {
            intent.content_hash = null;
            intent.version = null;
            intent.release = null;
        }
        try intent_specs.append(allocator, intent);
    }
    return specsToInstallRequirements(allocator, intent_specs.items);
}

/// Resolve a profile file's package specs without installing anything and
/// return the resolved state with the file's intent, for `mere profile lock`.
pub fn lockPackageSpecs(
    ctx: *Context,
    specs: []const generation.PackageSpec,
    client: download.TransferClient,
    mode: LockMode,
) !generation.GenerationManifest {
    if (specs.len == 0) {
        return ctx.fail(error.InvalidInput, "package", "no package specs provided");
    }
    const config = ctx.configuration orelse {
        return ctx.fail(error.InvalidConfig, "configuration", "no configuration loaded");
    };
    try config.validate();

    var repocaches = try repo_sources.createCaches(ctx, &config);
    defer {
        for (repocaches.items) |rc| {
            rc.deinit();
            ctx.allocator.destroy(rc);
        }
        repocaches.deinit(ctx.allocator);
    }
    try repo_sources.requireRepositories(ctx, repocaches.items);

    // A locked entry whose state its constraint excludes is resolved again
    // from its intent, as --update would, and reported.
    try requireConsistentSpecs(ctx, specs, true);
    var reproduced: std.ArrayList(generation.PackageSpec) = .empty;
    defer reproduced.deinit(ctx.allocator);
    var preferred: std.ArrayList(resolver.PreferredSelection) = .empty;
    defer preferred.deinit(ctx.allocator);
    if (mode == .reproduce) {
        var stale = false;
        for (specs) |spec| {
            var entry = spec;
            if (spec.content_hash != null and contradictsConstraint(spec)) {
                stale = true;
                const segments = [_]mere.ui.Segment{
                    .{ .text = "resolving ", .kind = .normal },
                    .{ .text = spec.name, .kind = .detail },
                    .{ .text = " again: its constraint ", .kind = .normal },
                    .{ .text = spec.constraint_expr.?, .kind = .detail },
                    .{ .text = " does not allow the recorded version ", .kind = .normal },
                    .{ .text = spec.version.?, .kind = .detail },
                };
                emit.logSegmentsSeverity(ctx, .profile, .info, &segments);
                entry.version = null;
                entry.release = null;
                entry.content_hash = null;
            }
            try reproduced.append(ctx.allocator, entry);
        }
        // The dependency locks were resolved for the old artifact, so they
        // stop being hard constraints: each is held while it still fits and
        // moves or drops out when the new resolution needs otherwise.
        if (stale) {
            var kept: usize = 0;
            for (reproduced.items) |entry| {
                if (entry.requested) {
                    reproduced.items[kept] = entry;
                    kept += 1;
                    continue;
                }
                const locked_hash = entry.content_hash orelse continue;
                const version = entry.version orelse continue;
                const release = entry.release orelse continue;
                // A profile entry does not record its artifact's
                // architecture, so the lock is offered for this machine's
                // and for "any"; the content hash matches at most one.
                for ([_][]const u8{ resolver.currentTargetArch(), "any" }) |arch| {
                    try preferred.append(ctx.allocator, .{
                        .name = entry.name,
                        .version = version,
                        .release = release,
                        .arch = arch,
                        .content_hash = locked_hash,
                        .allow_upgrade = false,
                    });
                }
            }
            reproduced.shrinkRetainingCapacity(kept);
        }
    }

    var requirements = switch (mode) {
        .reproduce => try specsToInstallRequirements(ctx.allocator, reproduced.items),
        .update => try specsToIntentRequirements(ctx.allocator, specs),
    };
    defer deinitInstallRootRequirements(ctx.allocator, &requirements);
    const resolver_requirements = try installRequirementsToResolverRequirements(ctx.allocator, requirements.items);
    defer ctx.allocator.free(resolver_requirements);

    var resolution = try resolveProfile(ctx, repocaches.items, resolver_requirements, preferred.items, client, .automatic);
    defer resolution.deinit();
    resolution.setRequirementIntent(requirements.items);

    var locked = generation.GenerationManifest.initRoot(ctx.allocator);
    errdefer locked.deinit();
    for (resolution.plan.sorted) |resolved| {
        const pkg = resolved.pkg;
        try locked.addPackageWithIntent(
            pkg.name orelse continue,
            pkg.version orelse "",
            pkg.release orelse 0,
            pkg.arch orelse "",
            "",
            pkg.content_hash,
            resolved.requested,
            resolved.constraint_expr,
        );
    }
    return locked;
}

pub fn upgradePackagesFromConfig(
    ctx: *Context,
    pkg_names: []const []const u8,
    client: download.TransferClient,
    verify_store: bool,
    sync_policy: SyncPolicy,
    profile_name: []const u8,
    dry_run: bool,
) !InstallCommandOutcome {
    const config = ctx.configuration orelse {
        return ctx.fail(error.InvalidConfig, "configuration", "no configuration loaded");
    };
    try config.validate();

    var initial_profile_state: ?generation.GenerationManifest = null;
    defer if (initial_profile_state) |*state_manifest| state_manifest.deinit();
    if (!dry_run) {
        initial_profile_state = try loadProfileState(ctx, profile_name);
    }
    const expected_profile_state = if (initial_profile_state) |*state_manifest| state_manifest else null;

    const phase_name: []const u8 = if (pkg_names.len == 0) profile_name else if (pkg_names.len == 1) pkg_names[0] else "multiple";
    emit.phaseStart(ctx, .upgrade, .{ .name = phase_name });
    errdefer emit.phaseEnd(ctx, .upgrade, false);

    var repocaches = try repo_sources.createCaches(ctx, &config);
    defer {
        for (repocaches.items) |rc| {
            rc.deinit();
            ctx.allocator.destroy(rc);
        }
        repocaches.deinit(ctx.allocator);
    }
    try repo_sources.requireRepositories(ctx, repocaches.items);

    var requested_state = try loadRequestedRootsState(ctx, profile_name);
    defer requested_state.deinit(ctx.allocator);
    if (requested_state.packages.items.len == 0) {
        return ctx.fail(error.InvalidInput, profile_name, "profile has no requested packages to upgrade");
    }

    for (pkg_names) |name| {
        var found = false;
        for (requested_state.packages.items) |root| {
            if (std.mem.eql(u8, root.name, name)) {
                found = true;
                break;
            }
        }
        if (!found) return ctx.fail(error.InvalidInput, name, "package is not an explicitly requested root");
    }

    const resolver_requirements = try ctx.allocator.alloc(resolver.Requirement, requested_state.packages.items.len);
    defer ctx.allocator.free(resolver_requirements);
    for (requested_state.packages.items, 0..) |pkg, index| {
        resolver_requirements[index] = .{
            .name = pkg.name,
            .constraint_expr = pkg.constraint_expr,
        };
    }

    var preferred_selections_state = try loadCurrentGenerationPreferences(ctx, profile_name);
    defer preferred_selections_state.deinit();
    preferred_selections_state.setUpgradeTargets(requested_state.packages.items, pkg_names);

    var resolution = try resolveProfile(
        ctx,
        repocaches.items,
        resolver_requirements,
        preferred_selections_state.selections,
        client,
        sync_policy,
    );
    defer resolution.deinit();
    resolution.setRequestedIntent(requested_state.packages.items);

    if (dry_run) {
        emitResolutionDiff(ctx, profile_name, resolution.plan.sorted, .upgrade);
        emit.logLineSeverity(ctx, .upgrade, .info, "dry run: no changes made");
        emit.phaseEnd(ctx, .upgrade, true);
        return .completed;
    }

    const behavior = try realizeProfile(ctx, &resolution, client, verify_store, profile_name, null, .upgrade, expected_profile_state);
    emit.phaseEnd(ctx, .upgrade, true);
    return switch (behavior) {
        .store_only_system_deferred => .store_only_system_activation_deferred,
        .store_only_requested, .activate_profile => .completed,
    };
}

pub fn uninstallPackagesFromConfig(
    ctx: *Context,
    pkg_names: []const []const u8,
    client: download.TransferClient,
    verify_store: bool,
    sync_policy: SyncPolicy,
    profile_name: []const u8,
    cascade: bool,
    dry_run: bool,
) !?[]const u8 {
    if (pkg_names.len == 0) return "No package names provided";

    const config = ctx.configuration orelse return "No configuration loaded";
    try config.validate();

    var initial_profile_state: ?generation.GenerationManifest = null;
    defer if (initial_profile_state) |*state_manifest| state_manifest.deinit();
    if (!dry_run) {
        initial_profile_state = try loadProfileState(ctx, profile_name);
    }
    const expected_profile_state = if (initial_profile_state) |*state_manifest| state_manifest else null;

    const phase_name: []const u8 = if (pkg_names.len == 1) pkg_names[0] else "multiple";
    emit.phaseStart(ctx, .uninstall, .{ .name = phase_name });
    errdefer emit.phaseEnd(ctx, .uninstall, false);

    var repocaches = try repo_sources.createCaches(ctx, &config);
    defer {
        for (repocaches.items) |rc| {
            rc.deinit();
            ctx.allocator.destroy(rc);
        }
        repocaches.deinit(ctx.allocator);
    }

    var requested_state = try buildRequestedRootsAfterRemove(ctx, profile_name, pkg_names);
    defer requested_state.deinit(ctx.allocator);

    if (requested_state.removed_count == 0 and requested_state.packages.items.len == 0) {
        return "No requested packages matched";
    }

    if (requested_state.packages.items.len > 0) {
        // Build resolver requirements from remaining roots
        var resolver_requirements = try ctx.allocator.alloc(resolver.Requirement, requested_state.packages.items.len);
        defer ctx.allocator.free(resolver_requirements);
        for (requested_state.packages.items, 0..) |pkg, i| {
            resolver_requirements[i] = .{
                .name = pkg.name,
                .constraint_expr = pkg.constraint_expr,
            };
        }

        var preferred_selections_state = try loadCurrentGenerationPreferences(ctx, profile_name);
        defer preferred_selections_state.deinit();
        preferred_selections_state.holdAll();

        // Resolve
        var resolution = try resolveProfile(ctx, repocaches.items, resolver_requirements, preferred_selections_state.selections, client, sync_policy);
        defer resolution.deinit();

        if (requested_state.removed_count == 0) {
            var matched_dependency = false;
            for (pkg_names) |name| {
                if (resolution.containsPackage(name)) {
                    matched_dependency = true;
                    break;
                }
            }
            if (!matched_dependency) return "No requested packages matched";
        }

        // Check if removed packages are still in the resolved set as transitive
        // deps. Loop to a fixed point: each cascade round only accounts for the
        // one removed_name it processed, so another requested removal that's
        // still pulled in by a different, unrelated dependent wouldn't be
        // caught by a single pass - keep re-checking all pkg_names against the
        // latest resolution until none of them remain.
        while (true) {
            var still_required: ?[]const u8 = null;
            for (pkg_names) |removed_name| {
                if (resolution.containsPackage(removed_name)) {
                    still_required = removed_name;
                    break;
                }
            }
            const removed_name = still_required orelse break;

            // Find which resolved packages directly depend on the removed one
            var dependents: std.ArrayList(u8) = .empty;
            defer dependents.deinit(ctx.allocator);
            for (resolution.plan.sorted) |resolved| {
                // A package that provides its own name is not its own dependent.
                if (std.mem.eql(u8, resolved.pkg.name orelse "", removed_name)) continue;
                for (resolved.dependency_names) |dep_name| {
                    if (std.mem.eql(u8, dep_name, removed_name)) {
                        if (dependents.items.len > 0) try dependents.appendSlice(ctx.allocator, ", ");
                        try dependents.appendSlice(ctx.allocator, resolved.pkg.name orelse "unknown");
                        break;
                    }
                }
            }

            if (!cascade) {
                return ctx.failWith(error.RequiredByDependents, .{
                    .subject = removed_name,
                    .hint = "add --cascade to remove the packages that need it as well",
                }, "required by {s}", .{dependents.items});
            }

            // Cascade: find requested roots that transitively depend on the removed package
            var all_dependents = try findTransitiveDependents(ctx.allocator, resolution.plan.sorted, removed_name);
            defer all_dependents.deinit();

            var roots_to_remove = std.StringHashMap(void).init(ctx.allocator);
            defer roots_to_remove.deinit();
            for (pkg_names) |name| try roots_to_remove.put(name, {});

            for (requested_state.packages.items) |root_pkg| {
                if (all_dependents.contains(root_pkg.name)) {
                    try roots_to_remove.put(root_pkg.name, {});
                }
            }

            // Rebuild requested state without cascaded roots
            var i: usize = 0;
            while (i < requested_state.packages.items.len) {
                if (roots_to_remove.contains(requested_state.packages.items[i].name)) {
                    var removed = requested_state.packages.orderedRemove(i);
                    removed.deinit(ctx.allocator);
                    continue;
                }
                i += 1;
            }

            // Re-resolve with reduced roots
            if (requested_state.packages.items.len > 0) {
                resolution.deinit();
                const new_reqs = try ctx.allocator.alloc(resolver.Requirement, requested_state.packages.items.len);
                defer ctx.allocator.free(new_reqs);
                for (requested_state.packages.items, 0..) |pkg, ri| {
                    new_reqs[ri] = .{ .name = pkg.name, .constraint_expr = pkg.constraint_expr };
                }
                resolution = try resolveProfile(ctx, repocaches.items, new_reqs, preferred_selections_state.selections, client, sync_policy);
                resolution.setRequestedIntent(requested_state.packages.items);
            } else {
                // All roots removed. Do NOT deinit `resolution` here - the
                // caller's `defer resolution.deinit()` (set up right after
                // the initial resolveProfile call) still owns it and will
                // clean it up exactly once when this function returns.
                // Deiniting it here too was a double-free: harmless while
                // cascade only ever ran a single round, but a real crash
                // once a second round could reach this branch.
                if (dry_run) {
                    emitResolutionDiff(ctx, profile_name, &.{}, .uninstall);
                    emit.logLineSeverity(ctx, .uninstall, .info, "dry run: no changes made");
                } else {
                    emitResolutionDiff(ctx, profile_name, &.{}, .uninstall);
                    const empty: [0]generation.PackageEntry = .{};
                    try applyProfileRealizationIfUnchanged(ctx, profile_name, &empty, verify_store, .uninstall, expected_profile_state);
                }
                emit.phaseEnd(ctx, .uninstall, true);
                return null;
            }
        }

        // Realize
        resolution.setRequestedIntent(requested_state.packages.items);
        if (dry_run) {
            emitResolutionDiff(ctx, profile_name, resolution.plan.sorted, .uninstall);
            emit.logLineSeverity(ctx, .uninstall, .info, "dry run: no changes made");
        } else {
            _ = try realizeProfile(ctx, &resolution, client, verify_store, profile_name, null, .uninstall, expected_profile_state);
        }
    } else {
        // All roots removed
        if (dry_run) {
            emitResolutionDiff(ctx, profile_name, &.{}, .uninstall);
            emit.logLineSeverity(ctx, .uninstall, .info, "dry run: no changes made");
        } else {
            emitResolutionDiff(ctx, profile_name, &.{}, .uninstall);
            const empty: [0]generation.PackageEntry = .{};
            try applyProfileRealizationIfUnchanged(ctx, profile_name, &empty, verify_store, .uninstall, expected_profile_state);
        }
    }

    emit.phaseEnd(ctx, .uninstall, true);
    return null;
}

/// Install packages to a profile or build target.
/// Used by the build orchestrator for dependency installation into build profiles.
pub fn installPackagesToProfile(
    ctx: *Context,
    repocaches: []*RepoCache,
    pkg_names: []const []const u8,
    client: download.TransferClient,
    verify_store: bool,
    force_sync: bool,
    profile_name: ?[]const u8,
    target_profile_path: ?[]const u8,
) !void {
    if (pkg_names.len == 0) return;

    var input_requirements = try parseInstallRootRequirements(ctx, pkg_names);
    defer deinitInstallRootRequirements(ctx.allocator, &input_requirements);

    var resolver_requirements: []resolver.Requirement = &.{};
    var owned_resolver_requirements: ?[]resolver.Requirement = null;
    defer if (owned_resolver_requirements) |items| ctx.allocator.free(items);
    var preferred_selections_state: ?PreferredSelectionsState = null;
    defer if (preferred_selections_state) |*state| state.deinit();
    var preferred_selections: []const resolver.PreferredSelection = &.{};

    var requested_state: ?RequestedRootsState = null;
    defer if (requested_state) |*state| state.deinit(ctx.allocator);

    const target_behavior = determineInstallTargetBehavior(profile_name, target_profile_path, store.isPrivileged());

    var initial_profile_state: ?generation.GenerationManifest = null;
    defer if (initial_profile_state) |*state_manifest| state_manifest.deinit();
    if (profile_name != null and target_profile_path == null) {
        initial_profile_state = try loadProfileState(ctx, profile_name.?);
    }
    const expected_profile_state = if (initial_profile_state) |*state_manifest| state_manifest else null;

    if (target_behavior == .activate_profile and target_profile_path == null and profile_name != null) {
        requested_state = try buildRequestedRootsAfterAdd(ctx, profile_name.?, input_requirements.items);
        owned_resolver_requirements = try buildProfileResolverRequirements(
            ctx.allocator,
            input_requirements.items,
            requested_state.?.packages.items,
        );
        resolver_requirements = owned_resolver_requirements.?;
        preferred_selections_state = try loadCurrentGenerationPreferences(ctx, profile_name.?);
        preferred_selections_state.?.setInstallTargets(input_requirements.items);
        preferred_selections = preferred_selections_state.?.selections;
    } else {
        owned_resolver_requirements = try installRequirementsToResolverRequirements(ctx.allocator, input_requirements.items);
        resolver_requirements = owned_resolver_requirements.?;
    }

    // Resolve
    var resolution = try resolveProfile(ctx, repocaches, resolver_requirements, preferred_selections, client, if (force_sync) .force else .automatic);
    defer resolution.deinit();
    if (requested_state) |*state| resolution.setRequestedIntent(state.packages.items);

    // Realize
    _ = try realizeProfile(ctx, &resolution, client, verify_store, profile_name, target_profile_path, .install, expected_profile_state);
}

const RequestedRootsState = struct {
    packages: std.ArrayList(RequestedPackage),
    changed: bool,
    removed_count: usize,

    fn deinit(self: *RequestedRootsState, allocator: std.mem.Allocator) void {
        for (self.packages.items) |*pkg| pkg.deinit(allocator);
        self.packages.deinit(allocator);
    }
};

const RequestedPackage = struct {
    name: []const u8,
    constraint_expr: ?[]const u8,

    fn deinit(self: *RequestedPackage, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        if (self.constraint_expr) |constraint| allocator.free(constraint);
    }
};

const PreferredSelectionsState = struct {
    selections: []resolver.PreferredSelection,
    manifest: ?generation.GenerationManifest = null,
    allocator: std.mem.Allocator,

    fn initEmpty(allocator: std.mem.Allocator) PreferredSelectionsState {
        return .{
            .selections = &.{},
            .manifest = null,
            .allocator = allocator,
        };
    }

    fn setUpgradeTargets(
        self: *PreferredSelectionsState,
        roots: []const RequestedPackage,
        names: []const []const u8,
    ) void {
        for (self.selections) |*selection| {
            selection.allow_upgrade = false;
            if (names.len == 0) {
                for (roots) |root| {
                    if (std.mem.eql(u8, selection.name, root.name)) {
                        selection.allow_upgrade = true;
                        break;
                    }
                }
            } else {
                for (names) |name| {
                    if (std.mem.eql(u8, selection.name, name)) {
                        selection.allow_upgrade = true;
                        break;
                    }
                }
            }
        }
    }

    fn holdAll(self: *PreferredSelectionsState) void {
        for (self.selections) |*selection| selection.allow_upgrade = false;
    }

    fn setInstallTargets(self: *PreferredSelectionsState, requirements: []const InstallRootRequirement) void {
        self.holdAll();
        for (self.selections) |*selection| {
            for (requirements) |requirement| {
                if (std.mem.eql(u8, selection.name, requirement.name)) {
                    selection.allow_upgrade = true;
                    break;
                }
            }
        }
    }

    fn deinit(self: *PreferredSelectionsState) void {
        if (self.selections.len > 0) self.allocator.free(self.selections);
        if (self.manifest) |*manifest_data| manifest_data.deinit();
    }
};

fn getProfileDir(ctx: *Context, profile_name: []const u8) ![]const u8 {
    return std.fs.path.join(ctx.allocator, &.{ ctx.root_path, "mere", "profiles", profile_name });
}

fn loadRequestedRootsState(ctx: *Context, profile_name: []const u8) !RequestedRootsState {
    // Read-only: dry runs rely on this. A missing profile has no requested
    // roots, and publication creates the profile directory when it commits.
    const profile_dir = try getProfileDir(ctx, profile_name);
    defer ctx.allocator.free(profile_dir);

    // Read package names from the current generation's profile.kdl
    var packages: std.ArrayList(RequestedPackage) = .empty;
    errdefer {
        for (packages.items) |*pkg| pkg.deinit(ctx.allocator);
        packages.deinit(ctx.allocator);
    }

    const manifest_opt = loadCurrentManifest(ctx, profile_name, profile_dir) catch |err| {
        return failCurrentStateRead(ctx, profile_dir, "failed to read current profile manifest", err);
    };
    if (manifest_opt) |manifest_data| {
        var current = manifest_data;
        defer current.deinit();

        for (current.packages.items) |pkg| {
            if (!pkg.requested) continue;
            const name_copy = ctx.allocator.dupe(u8, pkg.name) catch return error.OutOfMemory;
            errdefer ctx.allocator.free(name_copy);
            const constraint_copy = if (pkg.constraint_expr) |constraint|
                ctx.allocator.dupe(u8, constraint) catch return error.OutOfMemory
            else
                null;
            errdefer if (constraint_copy) |constraint| ctx.allocator.free(constraint);
            packages.append(ctx.allocator, .{
                .name = name_copy,
                .constraint_expr = constraint_copy,
            }) catch return error.OutOfMemory;
        }
    }

    return RequestedRootsState{
        .packages = packages,
        .changed = false,
        .removed_count = 0,
    };
}

fn loadCurrentManifest(ctx: *Context, profile_name: []const u8, profile_dir: []const u8) generation.GenerationError!?generation.GenerationManifest {
    const store_root = std.fs.path.join(ctx.allocator, &.{ ctx.root_path, "mere", "store" }) catch return generation.GenerationError.OutOfMemory;
    defer ctx.allocator.free(store_root);

    if (std.mem.eql(u8, profile_name, "system")) {
        const current_gen = try generation.getCurrentGeneration(ctx, profile_dir);
        const gen_num = current_gen orelse return null;
        const gen_path = try generation.getGenerationPath(ctx.allocator, profile_dir, gen_num);
        defer ctx.allocator.free(gen_path);
        const loaded_manifest = try generation.readManifest(ctx, store_root, gen_path);
        return @as(?generation.GenerationManifest, loaded_manifest);
    } else {
        const active_dir = (try profile_layout.activeDir(ctx, store_root, profile_dir)) orelse return null;
        defer ctx.allocator.free(active_dir);
        const prior_record = ctx.diagnostic_context;
        return generation.readManifest(ctx, store_root, active_dir) catch |err| switch (err) {
            generation.GenerationError.GenerationNotFound => {
                ctx.diagnostic_context = prior_record;
                return null;
            },
            else => err,
        };
    }
}

fn buildRequestedRootsAfterAdd(
    ctx: *Context,
    profile_name: []const u8,
    requirements: []const InstallRootRequirement,
) !RequestedRootsState {
    var state = try loadRequestedRootsState(ctx, profile_name);
    errdefer state.deinit(ctx.allocator);

    var package_index = std.StringHashMap(usize).init(ctx.allocator);
    defer package_index.deinit();

    for (state.packages.items, 0..) |pkg, idx| {
        try package_index.put(pkg.name, idx);
    }

    for (requirements) |req| {
        if (!req.requested) continue;
        if (package_index.get(req.name)) |idx| {
            const existing = &state.packages.items[idx];
            // Repeating an unconstrained install preserves an existing
            // constraint. Supplying a new constraint deliberately replaces it.
            if (req.intent_constraint) |new_constraint| {
                if (existing.constraint_expr == null or !std.mem.eql(u8, existing.constraint_expr.?, new_constraint)) {
                    if (existing.constraint_expr) |old_constraint| ctx.allocator.free(old_constraint);
                    existing.constraint_expr = try ctx.allocator.dupe(u8, new_constraint);
                    state.changed = true;
                }
            }
            continue;
        }

        const name_copy = try ctx.allocator.dupe(u8, req.name);
        const constraint_copy = if (req.intent_constraint) |expr|
            try ctx.allocator.dupe(u8, expr)
        else
            null;
        errdefer if (constraint_copy) |constraint| ctx.allocator.free(constraint);
        try state.packages.append(ctx.allocator, .{
            .name = name_copy,
            .constraint_expr = constraint_copy,
        });
        try package_index.put(state.packages.items[state.packages.items.len - 1].name, state.packages.items.len - 1);
        state.changed = true;
    }

    return state;
}

fn buildRequestedRootsAfterRemove(ctx: *Context, profile_name: []const u8, pkg_names: []const []const u8) !RequestedRootsState {
    var state = try loadRequestedRootsState(ctx, profile_name);
    errdefer state.deinit(ctx.allocator);

    var names_to_remove = std.StringHashMap(void).init(ctx.allocator);
    defer names_to_remove.deinit();

    for (pkg_names) |pkg_name| {
        try names_to_remove.put(pkg_name, {});
    }

    var i: usize = 0;
    while (i < state.packages.items.len) {
        if (names_to_remove.contains(state.packages.items[i].name)) {
            var removed = state.packages.orderedRemove(i);
            removed.deinit(ctx.allocator);
            state.changed = true;
            state.removed_count += 1;
            continue;
        }

        i += 1;
    }

    return state;
}

fn preferredSelectionsFromManifest(
    allocator: std.mem.Allocator,
    manifest_data: generation.GenerationManifest,
) !PreferredSelectionsState {
    const selections = try allocator.alloc(resolver.PreferredSelection, manifest_data.packages.items.len);
    errdefer allocator.free(selections);

    for (manifest_data.packages.items, 0..) |pkg, idx| {
        selections[idx] = .{
            .name = pkg.name,
            .version = pkg.version,
            .release = pkg.release,
            .arch = pkg.arch,
            .content_hash = pkg.content_hash,
        };
    }

    return .{
        .selections = selections,
        .manifest = manifest_data,
        .allocator = allocator,
    };
}

fn failCurrentStateRead(ctx: *Context, subject: []const u8, operation: []const u8, err: generation.GenerationError) anyerror {
    return ctx.remapOrFail(err, mapGenerationError(err), subject, operation);
}

fn loadCurrentGenerationPreferences(ctx: *Context, profile_name: []const u8) !PreferredSelectionsState {
    const profile_dir = try getProfileDir(ctx, profile_name);
    defer ctx.allocator.free(profile_dir);

    const store_root = std.fs.path.join(ctx.allocator, &.{ ctx.root_path, "mere", "store" }) catch return error.OutOfMemory;
    defer ctx.allocator.free(store_root);

    if (!std.mem.eql(u8, profile_name, "system")) {
        const root_path = (try profile_layout.activeDir(ctx, store_root, profile_dir)) orelse
            return PreferredSelectionsState.initEmpty(ctx.allocator);
        defer ctx.allocator.free(root_path);

        var manifest_data = generation.readManifest(ctx, store_root, root_path) catch |err| {
            return failCurrentStateRead(ctx, root_path, "failed to read current profile manifest", err);
        };
        errdefer manifest_data.deinit();

        return preferredSelectionsFromManifest(ctx.allocator, manifest_data);
    }

    const current_generation = generation.getCurrentGeneration(ctx, profile_dir) catch |err| {
        return switch (err) {
            generation.GenerationError.ProfilesNotFound => PreferredSelectionsState.initEmpty(ctx.allocator),
            else => failCurrentStateRead(ctx, profile_dir, "failed to read current generation", err),
        };
    } orelse return PreferredSelectionsState.initEmpty(ctx.allocator);

    const gen_path = try generation.getGenerationPath(ctx.allocator, profile_dir, current_generation);
    defer ctx.allocator.free(gen_path);

    var manifest_data = generation.readManifest(ctx, store_root, gen_path) catch |err| {
        return failCurrentStateRead(ctx, gen_path, "failed to read current generation manifest", err);
    };
    errdefer manifest_data.deinit();

    return preferredSelectionsFromManifest(ctx.allocator, manifest_data);
}

fn parseInstallRootRequirements(
    ctx: *Context,
    pkg_tokens: []const []const u8,
) !std.ArrayList(InstallRootRequirement) {
    const allocator = ctx.allocator;
    var requirements: std.ArrayList(InstallRootRequirement) = .empty;
    errdefer deinitInstallRootRequirements(allocator, &requirements);

    var requirement_index = std.StringHashMap(usize).init(allocator);
    defer requirement_index.deinit();

    for (pkg_tokens) |token| {
        const parsed = version_constraint.splitRequirementToken(token) catch {
            return ctx.fail(error.InvalidInput, token, "not a package name, or a name with a version constraint such as jq>=1.7");
        };

        const name_copy = try allocator.dupe(u8, parsed.name);
        errdefer allocator.free(name_copy);

        const canonical_constraint = if (parsed.constraint_expr) |expr|
            try version_constraint.canonicalizeConstraintExpr(allocator, expr)
        else
            null;
        errdefer if (canonical_constraint) |expr| allocator.free(expr);

        if (requirement_index.get(parsed.name)) |idx| {
            const existing = &requirements.items[idx];
            allocator.free(existing.name);
            existing.name = name_copy;
            if (existing.constraint_expr) |old_expr| allocator.free(old_expr);
            existing.constraint_expr = canonical_constraint;
            continue;
        }

        try requirements.append(allocator, .{
            .name = name_copy,
            .constraint_expr = canonical_constraint,
            .intent_constraint = if (canonical_constraint) |constraint|
                try allocator.dupe(u8, constraint)
            else
                null,
        });
        try requirement_index.put(requirements.items[requirements.items.len - 1].name, requirements.items.len - 1);
    }

    return requirements;
}

fn deinitInstallRootRequirements(
    allocator: std.mem.Allocator,
    requirements: *std.ArrayList(InstallRootRequirement),
) void {
    for (requirements.items) |*req| req.deinit(allocator);
    requirements.deinit(allocator);
}

/// Convert PackageSpec entries (from profile.kdl) into InstallRootRequirements.
/// Maps the input gradient: content-hash → exact match, version+release → constraint, name → unconstrained.
fn specsToInstallRequirements(
    allocator: std.mem.Allocator,
    specs: []const generation.PackageSpec,
) !std.ArrayList(InstallRootRequirement) {
    var requirements: std.ArrayList(InstallRootRequirement) = .empty;
    errdefer deinitInstallRootRequirements(allocator, &requirements);

    for (specs) |spec| {
        const name_copy = try allocator.dupe(u8, spec.name);
        errdefer allocator.free(name_copy);

        var content_hash_copy: ?[]const u8 = null;
        errdefer if (content_hash_copy) |hc| allocator.free(hc);

        var constraint: ?[]const u8 = null;
        errdefer if (constraint) |cc| allocator.free(cc);

        if (spec.content_hash) |h| {
            content_hash_copy = try allocator.dupe(u8, h);
        } else if (spec.version) |v| {
            constraint = if (spec.release) |r|
                try allocator.print("=={s}-{d}", .{ v, r })
            else
                try allocator.print("=={s}", .{v});
        } else if (spec.constraint_expr) |intent| {
            // A spec with only a constraint (`package "zig" constraint=">=0.17"`)
            // must reach the resolver, not just the recorded intent.
            constraint = try allocator.dupe(u8, intent);
        }

        try requirements.append(allocator, .{
            .name = name_copy,
            .constraint_expr = constraint,
            .content_hash = content_hash_copy,
            .requested = spec.requested,
            .intent_constraint = if (spec.constraint_expr) |intent|
                try allocator.dupe(u8, intent)
            else if (spec.requested)
                if (constraint) |resolved_constraint| try allocator.dupe(u8, resolved_constraint) else null
            else
                null,
        });
    }

    return requirements;
}

fn installRequirementsToResolverRequirements(
    allocator: std.mem.Allocator,
    requirements: []const InstallRootRequirement,
) ![]resolver.Requirement {
    const out = try allocator.alloc(resolver.Requirement, requirements.len);
    for (requirements, 0..) |req, idx| {
        out[idx] = .{
            .name = req.name,
            .constraint_expr = req.constraint_expr,
            .content_hash = req.content_hash,
        };
    }
    return out;
}

fn buildProfileResolverRequirements(
    allocator: std.mem.Allocator,
    explicit_requirements: []const InstallRootRequirement,
    packages: []const RequestedPackage,
) ![]resolver.Requirement {
    var seen = std.StringHashMap(void).init(allocator);
    defer seen.deinit();
    for (explicit_requirements) |requirement| try seen.put(requirement.name, {});

    var count = explicit_requirements.len;
    for (packages) |pkg| {
        if (!seen.contains(pkg.name)) count += 1;
    }

    seen.clearRetainingCapacity();
    const out = try allocator.alloc(resolver.Requirement, count);
    var idx: usize = 0;
    for (explicit_requirements) |req| {
        var constraint = req.constraint_expr;
        // An unconstrained repeated install keeps the persisted root
        // constraint. Exact profile specs continue to select their recorded
        // content hash regardless of future intent.
        if (req.requested and req.content_hash == null and req.intent_constraint == null) {
            for (packages) |pkg| {
                if (std.mem.eql(u8, pkg.name, req.name)) {
                    constraint = pkg.constraint_expr;
                    break;
                }
            }
        }
        out[idx] = .{
            .name = req.name,
            .constraint_expr = constraint,
            .content_hash = req.content_hash,
        };
        idx += 1;
        try seen.put(req.name, {});
    }

    for (packages) |pkg| {
        if (seen.contains(pkg.name)) continue;
        out[idx] = .{
            .name = pkg.name,
            .constraint_expr = pkg.constraint_expr,
        };
        idx += 1;
    }

    std.debug.assert(idx == count);
    return out;
}

const InstallPlan = struct {
    resolution: resolver.ResolutionResult,
    sorted: []resolver.ResolvedPackage,
};

/// Result of resolving a profile to a concrete package set.
/// Owns the resolution and arena; caller must deinit.
pub const ProfileResolution = struct {
    plan: InstallPlan,
    arena: std.heap.ArenaAllocator,
    loaded_keys: std.ArrayList(sign.LoadedKey),
    allocator: std.mem.Allocator,

    pub fn deinit(self: *ProfileResolution) void {
        // Free package strings (owned by ctx.allocator), then tear down the arena.
        for (self.plan.resolution.packages) |*resolved| {
            resolved.pkg.deinit();
        }
        for (self.loaded_keys.items) |*key| key.deinit(self.allocator);
        self.loaded_keys.deinit(self.allocator);
        self.arena.deinit();
    }

    /// Mark the durable roots whose intent should be written into the next
    /// profile generation. Constraints are borrowed until realization copies
    /// them into owned PackageEntry values.
    fn setRequestedIntent(self: *ProfileResolution, roots: []const RequestedPackage) void {
        for (self.plan.resolution.packages) |*resolved| setResolvedIntent(resolved, roots);
        for (self.plan.sorted) |*resolved| setResolvedIntent(resolved, roots);
    }

    fn setRequirementIntent(self: *ProfileResolution, requirements: []const InstallRootRequirement) void {
        for (self.plan.resolution.packages) |*resolved| setResolvedRequirementIntent(resolved, requirements);
        for (self.plan.sorted) |*resolved| setResolvedRequirementIntent(resolved, requirements);
    }

    /// Check whether a package name appears in the resolved set.
    pub fn containsPackage(self: *const ProfileResolution, name: []const u8) bool {
        for (self.plan.sorted) |resolved| {
            if (resolved.pkg.name) |n| {
                if (std.mem.eql(u8, n, name)) return true;
            }
        }
        return false;
    }
};

fn setResolvedIntent(resolved: *resolver.ResolvedPackage, roots: []const RequestedPackage) void {
    resolved.requested = false;
    resolved.constraint_expr = null;
    const name = resolved.pkg.name orelse return;
    for (roots) |root| {
        if (std.mem.eql(u8, root.name, name)) {
            resolved.requested = true;
            resolved.constraint_expr = root.constraint_expr;
            return;
        }
    }
}

fn setResolvedRequirementIntent(resolved: *resolver.ResolvedPackage, requirements: []const InstallRootRequirement) void {
    resolved.requested = false;
    resolved.constraint_expr = null;
    const name = resolved.pkg.name orelse return;
    for (requirements) |requirement| {
        if (requirement.requested and std.mem.eql(u8, requirement.name, name)) {
            resolved.requested = true;
            resolved.constraint_expr = requirement.intent_constraint;
            return;
        }
    }
}

/// Resolve a list of package-name tokens (each optionally carrying a
/// version constraint, e.g. "openssl>=3.0" — the same syntax
/// installPackagesToProfile accepts) into a ProfileResolution, without
/// installing anything. Used by build orchestration to compute a cache key
/// from the actual resolved package versions, not just a recipe's raw
/// dependency name list — otherwise a repo sync that bumps a dependency's
/// version is invisible to the cache and a stale profile gets served
/// forever. Mirrors exactly how installPackagesToProfile itself resolves
/// unconstrained dependency tokens (no preferred selections), so the
/// resolution here matches what installing these tokens would actually do.
pub fn resolveDependencyTokens(
    ctx: *Context,
    repocaches: []*RepoCache,
    pkg_tokens: []const []const u8,
    client: download.TransferClient,
    force_sync: bool,
) !ProfileResolution {
    var input_requirements = try parseInstallRootRequirements(ctx, pkg_tokens);
    defer deinitInstallRootRequirements(ctx.allocator, &input_requirements);

    const resolver_requirements = try installRequirementsToResolverRequirements(ctx.allocator, input_requirements.items);
    defer ctx.allocator.free(resolver_requirements);

    return resolveProfile(ctx, repocaches, resolver_requirements, &.{}, client, if (force_sync) .force else .automatic);
}

/// Resolve a profile: sync repos, resolve dependencies, return the resolved package set.
/// No side effects on the store or profile — purely computes the resolution.
pub fn resolveProfile(
    ctx: *Context,
    repocaches: []*RepoCache,
    requirements: []const resolver.Requirement,
    preferred_selections: []const resolver.PreferredSelection,
    client: download.TransferClient,
    sync_policy: SyncPolicy,
) !ProfileResolution {
    var loaded_keys = try sign.loadAllKeys(ctx);
    errdefer {
        for (loaded_keys.items) |*key| key.deinit(ctx.allocator);
        loaded_keys.deinit(ctx.allocator);
    }

    var sync_result = try repo_sync.synchronize(ctx, repocaches, client, .{
        .policy = sync_policy,
    }, loaded_keys.items);
    defer sync_result.deinit(ctx.allocator);
    for (sync_result.outcomes.items) |outcome| {
        switch (outcome.status) {
            .ready => {},
            .failed => return ctx.failFmt(outcome.failure orelse error.RepositoryUnavailable, outcome.name, "repository synchronization failed: {s}", .{outcome.why()}),
            .not_found => return ctx.fail(error.RepositoryNotFound, outcome.name, "repository not found"),
        }
    }

    var arena = std.heap.ArenaAllocator.init(ctx.allocator);
    errdefer arena.deinit();

    var plan = try resolveInstallPlan(ctx, repocaches, requirements, preferred_selections, arena.allocator());
    errdefer plan.resolution.deinit();

    return ProfileResolution{
        .plan = plan,
        .arena = arena,
        .loaded_keys = loaded_keys,
        .allocator = ctx.allocator,
    };
}

/// A profile as it is installed, with how its packages depend on one another.
pub const InstalledProfile = struct {
    /// The profile's current manifest: what is installed, and which
    /// packages were asked for.
    manifest: generation.GenerationManifest,
    /// The requested packages resolved again with every installed version
    /// held. The manifest does not record dependencies; this does.
    resolution: ProfileResolution,
    /// The resolution chose exactly the installed packages. When a
    /// repository no longer offers an installed version, the resolver picks
    /// another, and the dependencies it reports are the other version's.
    matches_installed: bool,
    repocaches: std.ArrayList(*RepoCache),
    allocator: std.mem.Allocator,

    pub fn deinit(self: *InstalledProfile) void {
        self.resolution.deinit();
        for (self.repocaches.items) |rc| {
            rc.deinit();
            self.allocator.destroy(rc);
        }
        self.repocaches.deinit(self.allocator);
        self.manifest.deinit();
    }
};

/// The current manifest of a profile: what is installed in it and which
/// packages were asked for. Null when the profile exists but has nothing
/// installed; a profile that does not exist is a profile_not_found failure.
pub fn loadInstalledManifest(ctx: *Context, profile_name: []const u8) !?generation.GenerationManifest {
    const profile_dir = try getProfileDir(ctx, profile_name);
    defer ctx.allocator.free(profile_dir);
    std.Io.Dir.accessAbsolute(path.currentIo(), profile_dir, .{}) catch |err| switch (err) {
        error.FileNotFound => return ctx.failWith(error.ProfileNotFound, .{ .subject = profile_name }, "{s} does not exist", .{profile_dir}),
        error.AccessDenied => return ctx.fail(error.PermissionDenied, profile_dir, "cannot read the profile"),
        else => return ctx.fail(error.FileSystem, profile_dir, "cannot read the profile"),
    };
    return loadCurrentManifest(ctx, profile_name, profile_dir) catch |err| {
        return failCurrentStateRead(ctx, profile_dir, "failed to read current profile manifest", err);
    };
}

/// Resolve the requested packages of `manifest_data`, a profile's current
/// manifest, again from cached repository metadata and holding every
/// installed version, to learn how its packages depend on one another.
/// Uninstall finds a package's dependents the same way. Takes ownership of
/// the manifest, also on failure.
pub fn resolveInstalledProfile(ctx: *Context, manifest_data: generation.GenerationManifest, client: download.TransferClient) !InstalledProfile {
    var owned_manifest = manifest_data;
    errdefer owned_manifest.deinit();
    const config = ctx.configuration orelse {
        return ctx.fail(error.InvalidConfig, "configuration", "no configuration loaded");
    };
    try config.validate();

    var repocaches = try repo_sources.createCaches(ctx, &config);
    errdefer {
        for (repocaches.items) |rc| {
            rc.deinit();
            ctx.allocator.destroy(rc);
        }
        repocaches.deinit(ctx.allocator);
    }
    try repo_sources.requireRepositories(ctx, repocaches.items);

    var requirements: std.ArrayList(resolver.Requirement) = .empty;
    defer requirements.deinit(ctx.allocator);
    for (owned_manifest.packages.items) |pkg| {
        if (!pkg.requested) continue;
        try requirements.append(ctx.allocator, .{ .name = pkg.name, .constraint_expr = pkg.constraint_expr });
    }

    const selections = try ctx.allocator.alloc(resolver.PreferredSelection, owned_manifest.packages.items.len);
    defer ctx.allocator.free(selections);
    for (owned_manifest.packages.items, selections) |pkg, *selection| selection.* = .{
        .name = pkg.name,
        .version = pkg.version,
        .release = pkg.release,
        .arch = pkg.arch,
        .content_hash = pkg.content_hash,
        .allow_upgrade = false,
    };

    // A repository that no longer offers a requested package fails here;
    // nothing short of the whole resolution can say what depends on what.
    var resolution = resolveProfile(ctx, repocaches.items, requirements.items, selections, client, .no_sync) catch |err|
        return ctx.addContext(err, "resolving the profile's requested packages from cached repository metadata", .{});
    errdefer resolution.deinit();

    var matches = resolution.plan.sorted.len == owned_manifest.packages.items.len;
    if (matches) for (owned_manifest.packages.items) |pkg| {
        const found = for (resolution.plan.sorted) |resolved| {
            if (std.mem.eql(u8, resolved.pkg.name orelse "", pkg.name)) break resolved;
        } else null;
        if (found == null or !std.mem.eql(u8, found.?.pkg.content_hash, pkg.content_hash)) {
            matches = false;
            break;
        }
    };

    return .{
        .manifest = owned_manifest,
        .resolution = resolution,
        .matches_installed = matches,
        .repocaches = repocaches,
        .allocator = ctx.allocator,
    };
}

/// Realize a resolved profile: download archives outside the store lock, then
/// admit packages, create generations, and activate while the lock is held.
/// The profile state is rechecked before publication.
/// The phase parameter controls how UI output is labeled.
pub fn realizeProfile(
    ctx: *Context,
    resolution: *ProfileResolution,
    client: download.TransferClient,
    verify_store: bool,
    profile_name: ?[]const u8,
    target_profile_path: ?[]const u8,
    phase: ui.Phase,
    expected_profile_state: ?*const generation.GenerationManifest,
) !InstallTargetBehavior {
    const target_behavior = determineInstallTargetBehavior(profile_name, target_profile_path, store.isPrivileged());
    if (target_behavior == .store_only_system_deferred) {
        if (ctx.plan_collector) |collector| collector.activation_deferred = true;
    }

    var owned_profile_state: ?generation.GenerationManifest = null;
    defer if (owned_profile_state) |*state_manifest| state_manifest.deinit();
    if (expected_profile_state == null and profile_name != null and target_profile_path == null) {
        owned_profile_state = try loadProfileState(ctx, profile_name.?);
    }
    const profile_state = expected_profile_state orelse if (owned_profile_state) |*state_manifest| state_manifest else null;

    // Check if the resolved set matches the current profile — skip everything if unchanged
    if (target_profile_path == null) {
        if (profile_name) |prof_name| {
            if (profileMatchesResolution(ctx, prof_name, resolution.plan.sorted)) {
                if (std.mem.eql(u8, prof_name, "system") and store.isPrivileged()) {
                    const staged = activation.stageCurrentSystemBootArtifacts(
                        ctx,
                        if (verify_store) .full_store else .fast,
                    ) catch |err| {
                        return mapActivationFailure(ctx, err, "boot", "failed to stage boot artifacts");
                    };
                    if (staged > 0) {
                        emit.resultLine(ctx, phase, "staged boot artifacts for active system generation");
                    }
                }
                emit.resultLine(ctx, phase, "profile is already up to date");
                return target_behavior;
            }
        }
    }

    var archive_cache_paths = try prefetchMissingPackageArchives(ctx, resolution.plan.sorted, client);
    defer {
        for (archive_cache_paths.items) |cache_path| ctx.allocator.free(cache_path);
        archive_cache_paths.deinit(ctx.allocator);
    }

    ctx.acquireStoreLockForMutation() catch |err| return err;
    defer ctx.releaseStoreLock();

    // Resolution and archive downloads happen before locking. Re-read the
    // profile after that work so a concurrent publisher cannot be overwritten
    // by a stale realization.
    if (profile_name) |prof_name| {
        if (target_profile_path == null) {
            var current_profile_state = try loadProfileState(ctx, prof_name);
            defer if (current_profile_state) |*state_manifest| state_manifest.deinit();
            if (!manifestsEqual(
                profile_state,
                if (current_profile_state) |*current_manifest| current_manifest else null,
            )) {
                return ctx.fail(error.FileSystem, prof_name, "profile changed while packages were being prepared; retry the operation");
            }
        }
    }

    if (target_profile_path == null) {
        if (profile_name) |prof_name| {
            if (profileMatchesResolution(ctx, prof_name, resolution.plan.sorted)) {
                return target_behavior;
            }
        }
    }

    var installed_packages = try installResolvedPackagesFromArchives(
        ctx,
        resolution.plan.sorted,
        resolution.loaded_keys.items,
        archive_cache_paths.items,
    );

    defer {
        for (installed_packages.items) |*pkg_info| {
            pkg_info.deinit(ctx.allocator);
        }
        installed_packages.deinit(ctx.allocator);
    }

    // A plan describes a change to a profile. A store-only target changes
    // none, and a store-only install resolves just the requested packages,
    // so a profile diff would list the rest of the profile as removed.
    if (profile_name) |prof_name| {
        if (target_profile_path == null and target_behavior == .activate_profile) {
            emitResolutionDiff(ctx, prof_name, resolution.plan.sorted, phase);
        }
    }

    switch (target_behavior) {
        .activate_profile => {
            const target_step_name: []const u8 = if (target_profile_path != null) "profile link" else "activation";
            emit.stepStartLast(ctx, phase, target_step_name, true);
            var target_step_open = true;
            errdefer if (target_step_open) emit.stepEnd(ctx, phase, target_step_name, false);
            try applyInstallTargets(ctx, installed_packages.items, profile_name, target_profile_path, verify_store, phase);
            emit.stepEnd(ctx, phase, target_step_name, true);
            target_step_open = false;
        },
        .store_only_system_deferred => {
            emit.logLineSeverity(ctx, phase, .warn, "system activation deferred: packages were installed to the store; rerun as root to finalize and activate");
        },
        .store_only_requested => {},
    }

    return target_behavior;
}

fn resolveInstallPlan(
    ctx: *Context,
    repocaches: []*RepoCache,
    requirements: []const resolver.Requirement,
    preferred_selections: []const resolver.PreferredSelection,
    allocator: std.mem.Allocator,
) !InstallPlan {
    // 1. Resolve all dependencies with cycle detection and pin enforcement
    if (requirements.len == 1) {
        if (requirements[0].constraint_expr) |expr| {
            ctx.debug("resolving dependencies for: {s}{s}", .{ requirements[0].name, expr });
        } else {
            ctx.debug("resolving dependencies for: {s}", .{requirements[0].name});
        }
    } else {
        ctx.debug("resolving dependencies for {d} package roots", .{requirements.len});
    }
    const resolution = try resolver.withRequirements(ctx, requirements, repocaches, preferred_selections, allocator);

    ctx.debug("resolved {d} packages in install order:", .{resolution.packages.len});
    for (resolution.packages, 0..) |resolved, idx| {
        ctx.debug("  {d}: {s}-{s}-{d} (order: {d}, scc: {d})", .{
            idx,
            resolved.pkg.name.?,
            resolved.pkg.version.?,
            resolved.pkg.release.?,
            resolved.install_order,
            resolved.scc_id,
        });
    }

    // Report if any cycles were detected
    for (resolution.sccs, 0..) |scc, scc_idx| {
        if (scc.len > 1) {
            ctx.debug("cycle detected in SCC {d} with {d} packages:", .{ scc_idx, scc.len });
            for (scc) |pkg_idx| {
                const resolved = resolution.packages[pkg_idx];
                ctx.debug("  - {s}-{s}-{d}", .{
                    resolved.pkg.name.?,
                    resolved.pkg.version.?,
                    resolved.pkg.release.?,
                });
            }
        }
    }

    const sorted_packages = try allocator.alloc(resolver.ResolvedPackage, resolution.packages.len);
    @memcpy(sorted_packages, resolution.packages);
    std.mem.sort(resolver.ResolvedPackage, sorted_packages, {}, struct {
        fn lessThan(_: void, a: resolver.ResolvedPackage, b: resolver.ResolvedPackage) bool {
            return a.install_order < b.install_order;
        }
    }.lessThan);

    return InstallPlan{
        .resolution = resolution,
        .sorted = sorted_packages,
    };
}

fn installResolvedPackagesFromArchives(
    ctx: *Context,
    sorted_packages: []resolver.ResolvedPackage,
    loaded_keys: []const sign.LoadedKey,
    archive_cache_paths: []const []const u8,
) !std.ArrayList(generation.PackageEntry) {
    // Collect installed package info for generation creation
    var installed_packages: std.ArrayList(generation.PackageEntry) = .empty;
    errdefer {
        for (installed_packages.items) |*pkg_info| {
            pkg_info.deinit(ctx.allocator);
        }
        installed_packages.deinit(ctx.allocator);
    }

    for (sorted_packages, archive_cache_paths) |*resolved, cache_path| {
        ctx.debug("installing: {s}-{s}-{d}", .{
            resolved.pkg.name.?,
            resolved.pkg.version.?,
            resolved.pkg.release.?,
        });

        // If cache_path is empty, the package is already in the store — construct entry directly
        if (cache_path.len == 0) {
            const store_path = try store.constructStorePath(ctx, resolved.pkg.content_hash, resolved.pkg.name.?, resolved.pkg.version.?);
            admitExistingStoreObject(ctx, store_path, resolved.pkg.content_hash) catch |err| {
                ctx.allocator.free(store_path);
                return err;
            };

            installed_packages.append(ctx.allocator, generation.PackageEntry{
                .name = try ctx.allocator.dupe(u8, resolved.pkg.name.?),
                .version = try ctx.allocator.dupe(u8, resolved.pkg.version.?),
                .release = resolved.pkg.release.?,
                .arch = try ctx.allocator.dupe(u8, resolved.pkg.arch.?),
                .store_path = store_path,
                .content_hash = try ctx.allocator.dupe(u8, resolved.pkg.content_hash),
                .requested = resolved.requested,
                .constraint_expr = if (resolved.constraint_expr) |constraint|
                    try ctx.allocator.dupe(u8, constraint)
                else
                    null,
            }) catch |err| {
                ctx.allocator.free(store_path);
                return err;
            };
            continue;
        }

        var pkg_info = try installSinglePackageToStore(
            ctx,
            &resolved.pkg,
            resolved.repocache,
            cache_path,
            loaded_keys,
        );
        pkg_info.requested = resolved.requested;
        pkg_info.constraint_expr = if (resolved.constraint_expr) |constraint|
            try ctx.allocator.dupe(u8, constraint)
        else
            null;
        try installed_packages.append(ctx.allocator, pkg_info);
    }

    return installed_packages;
}

fn prefetchMissingPackageArchives(
    ctx: *Context,
    sorted_packages: []resolver.ResolvedPackage,
    client: download.TransferClient,
) !std.ArrayList([]const u8) {
    var requests: std.ArrayList(download.BatchDownloadRequest) = .empty;
    defer requests.deinit(ctx.allocator);

    var owned_urls: std.ArrayList([:0]const u8) = .empty;
    defer {
        for (owned_urls.items) |url| ctx.allocator.free(url);
        owned_urls.deinit(ctx.allocator);
    }

    var cache_paths: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (cache_paths.items) |path_buf| ctx.allocator.free(path_buf);
        cache_paths.deinit(ctx.allocator);
    }

    for (sorted_packages) |*resolved| {
        const cache_dir = try resolved.repocache.archiveCacheDir();
        defer ctx.allocator.free(cache_dir);
        path.ensureDirExists(cache_dir) catch |err| {
            return ctx.fail(err, cache_dir, "failed to create package cache directory");
        };

        const cache_path = try resolved.repocache.archiveCachePath(&resolved.pkg);
        errdefer ctx.allocator.free(cache_path);

        const in_cache = blk: {
            std.Io.Dir.accessAbsolute(path.currentIo(), cache_path, .{}) catch break :blk false;
            break :blk true;
        };

        if (in_cache) {
            try cache_paths.append(ctx.allocator, cache_path);
            continue;
        }

        // Not in cache — check if already in store before downloading
        if (try isResolvedPackageInStore(ctx, resolved)) {
            ctx.allocator.free(cache_path);
            const empty = try ctx.allocator.dupe(u8, "");
            try cache_paths.append(ctx.allocator, empty);
        } else {
            const archive_url = try resolved.repocache.archiveUrl(&resolved.pkg);
            errdefer ctx.allocator.free(archive_url);

            try requests.append(ctx.allocator, .{
                .url = archive_url,
                .dest_path = cache_path,
                .options = .{
                    .expected_hash = if (resolved.pkg.archive_hash.len > 0) resolved.pkg.archive_hash else null,
                },
            });
            try owned_urls.append(ctx.allocator, archive_url);
            try cache_paths.append(ctx.allocator, cache_path);
        }
    }

    if (requests.items.len > 0) {
        try download.downloadBatch(client, ctx, requests.items);
    }

    return cache_paths;
}

fn applyInstallTargets(
    ctx: *Context,
    installed_packages: []const generation.PackageEntry,
    profile_name: ?[]const u8,
    target_profile_path: ?[]const u8,
    verify_store: bool,
    phase: ui.Phase,
) !void {
    // 3. Create or publish the target profile realization, or symlink to a build profile
    if (target_profile_path) |profile_path| {
        // Symlink packages directly to the target profile (for build profiles)
        try symlinkPackagesToProfile(ctx, profile_path, installed_packages, phase);
    } else if (profile_name) |prof_name| {
        try applyProfileRealization(ctx, prof_name, installed_packages, verify_store, phase);
    }
}

/// Symlink packages directly to a target profile directory
/// This is used for build profiles where we don't create generations
fn symlinkPackagesToProfile(ctx: *Context, profile_path: []const u8, installed_packages: []const generation.PackageEntry, phase: ui.Phase) !void {
    ctx.debug("symlinking {d} packages to profile: {s}", .{ installed_packages.len, profile_path });

    const store_root = try std.fs.path.join(ctx.allocator, &.{ ctx.root_path, "mere", "store" });
    defer ctx.allocator.free(store_root);

    // Use the profile module's buildProfile function to create symlinks
    var result = profile.buildProfile(
        ctx.allocator,
        ctx,
        profile_path,
        store_root,
        installed_packages,
    ) catch |err| {
        ctx.debug("failed to build profile: {}", .{err});
        const diag = ctx.getDiagnosticContext();
        if (diag.details == null) {
            ctx.setDiagnosticContextFmt(profile_path, "failed to build profile: {s}", .{@errorName(err)});
        }
        return switch (err) {
            profile.ProfileError.PathConflict => error.ConflictingProvision,
            profile.ProfileError.PermissionDenied => error.PermissionDenied,
            profile.ProfileError.OutOfMemory => error.OutOfMemory,
            profile.ProfileError.InvalidStoreLayout => error.InvalidInput,
            else => error.FileSystem,
        };
    };
    defer result.deinit();

    // Check for conflicts
    if (result.conflicts.hasConflicts()) {
        const conflicts = result.conflicts.formatAllConflicts(ctx.allocator) catch
            return ctx.fail(error.ConflictingProvision, profile_path, "path conflicts detected (details unavailable: out of memory)");
        defer ctx.allocator.free(conflicts);
        return ctx.fail(error.ConflictingProvision, profile_path, conflicts);
    }

    const details = ctx.allocator.print(
        "{d} packages ({d} entries, {d} materialized, {d} reused, {d} ms)",
        .{
            installed_packages.len,
            result.stats.total_entries,
            result.stats.materialized_entries,
            result.stats.reused_entries,
            @divFloor(result.stats.duration_ns, std.time.ns_per_ms),
        },
    ) catch {
        return error.OutOfMemory;
    };
    defer ctx.allocator.free(details);

    const segments = [_]mere.ui.Segment{
        .{ .text = "build profile", .kind = .normal },
        .{ .text = " linked", .kind = .success },
        .{ .text = ": ", .kind = .normal },
        .{ .text = details, .kind = .detail },
    };
    // A step of a build, not its result: the build reports what it produced.
    emit.logSegmentsSeverity(ctx, phase, .info, &segments);
}

/// Remove a generation this call created when activating it failed. Left in
/// place it sits above the current generation without ever having been
/// activated, and GC retention counts it among the newest generations, so it
/// takes a slot that an earlier generation, a possible rollback target, would
/// otherwise have. The current generation is never removed, because
/// activation can fail after the pointer has switched. A failure to remove the
/// generation is logged at debug level and does not replace the activation
/// error.
fn discardUnactivatedGeneration(ctx: *Context, profile_dir: []const u8, gen_num: u32) void {
    // The failure being cleaned up after is the one to report.
    const prior_record = ctx.diagnostic_context;
    const current = generation.getCurrentGeneration(ctx, profile_dir) catch |err| {
        ctx.debug("kept generation {d}: cannot read the current generation: {s}", .{ gen_num, ctx.reasonFor(err) });
        ctx.diagnostic_context = prior_record;
        return;
    };
    if (current != null and current.? == gen_num) return;

    const gen_path = generation.getGenerationPath(ctx.allocator, profile_dir, gen_num) catch |err| {
        ctx.debug("kept generation {d}: {s}", .{ gen_num, @errorName(err) });
        return;
    };
    defer ctx.allocator.free(gen_path);
    path.deleteTreeAbsolute(gen_path) catch |err| {
        ctx.debug("could not remove unactivated generation {d}: {s}", .{ gen_num, @errorName(err) });
    };
}

/// Apply installed packages to the requested profile target.
/// System profiles create and activate generations; named profiles publish one
/// and make it current.
fn applyProfileRealizationIfUnchanged(
    ctx: *Context,
    prof_name: []const u8,
    installed_packages: []const generation.PackageEntry,
    verify_store: bool,
    phase: ui.Phase,
    expected_profile_state: ?*const generation.GenerationManifest,
) !void {
    ctx.acquireStoreLockForMutation() catch |err| return err;
    defer ctx.releaseStoreLock();

    var current_profile_state = try loadProfileState(ctx, prof_name);
    defer if (current_profile_state) |*state_manifest| state_manifest.deinit();
    if (!manifestsEqual(
        expected_profile_state,
        if (current_profile_state) |*current_manifest| current_manifest else null,
    )) {
        return ctx.fail(error.FileSystem, prof_name, "profile changed while packages were being prepared; retry the operation");
    }
    return applyProfileRealizationLocked(ctx, prof_name, installed_packages, verify_store, phase);
}

fn applyProfileRealization(
    ctx: *Context,
    prof_name: []const u8,
    installed_packages: []const generation.PackageEntry,
    verify_store: bool,
    phase: ui.Phase,
) !void {
    ctx.acquireStoreLockForMutation() catch |err| return err;
    defer ctx.releaseStoreLock();
    return applyProfileRealizationLocked(ctx, prof_name, installed_packages, verify_store, phase);
}

fn applyProfileRealizationLocked(ctx: *Context, prof_name: []const u8, installed_packages: []const generation.PackageEntry, verify_store: bool, phase: ui.Phase) !void {
    const profile_dir = try std.fs.path.join(ctx.allocator, &.{ ctx.root_path, "mere", "profiles", prof_name });
    defer ctx.allocator.free(profile_dir);

    const store_root = try std.fs.path.join(ctx.allocator, &.{ ctx.root_path, "mere", "store" });
    defer ctx.allocator.free(store_root);

    // Ensure profile directory exists
    path.ensureDirExists(profile_dir) catch |err| {
        ctx.setDiagnosticContext(profile_dir, "failed to create profile directory");
        return switch (err) {
            error.AccessDenied => error.PermissionDenied,
            else => error.FileSystem,
        };
    };

    if (std.mem.eql(u8, prof_name, "system")) {
        const current_gen = generation.getCurrentGeneration(ctx, profile_dir) catch |err| {
            return failCurrentStateRead(ctx, profile_dir, "failed to read current generation", err);
        };
        const gen_num = profile.createGeneration(
            ctx,
            profile_dir,
            store_root,
            installed_packages,
            current_gen,
        ) catch |err| {
            ctx.debug("failed to create generation: {}", .{err});
            const diag = ctx.getDiagnosticContext();
            if (diag.details == null) {
                ctx.setDiagnosticContextFmt(profile_dir, "failed to create generation: {s}", .{@errorName(err)});
            }
            return switch (err) {
                profile.ProfileError.PathConflict => error.ConflictingProvision,
                profile.ProfileError.PermissionDenied => error.PermissionDenied,
                profile.ProfileError.OutOfMemory => error.OutOfMemory,
                profile.ProfileError.InvalidStoreLayout => error.InvalidInput,
                else => error.FileSystem,
            };
        };

        emitGenerationStatus(ctx, "created", gen_num, prof_name, phase);

        fault_injection.hit(.install_before_activation) catch |err| switch (err) {
            error.InjectedFailure => {
                discardUnactivatedGeneration(ctx, profile_dir, gen_num);
                return ctx.failFmt(error.FileSystem, profile_dir, "the install failed before activating generation {d}", .{gen_num});
            },
        };
        const result = activation.activateSystemGeneration(
            ctx,
            gen_num,
            if (verify_store) .full_store else .fast,
        );
        fault_injection.hit(.install_after_activation) catch |err| switch (err) {
            error.InjectedFailure => {
                discardUnactivatedGeneration(ctx, profile_dir, gen_num);
                return ctx.failFmt(error.FileSystem, profile_dir, "the install failed after activating generation {d}", .{gen_num});
            },
        };

        if (result.outcome == .not_committed) {
            const failure = result.failure orelse activation.ActivationError.FileSystem;
            ctx.debug("failed to activate generation before commit: {}", .{failure});
            discardUnactivatedGeneration(ctx, profile_dir, gen_num);
            return mapActivationFailure(ctx, failure, profile_dir, "activation did not commit");
        }

        if (result.outcome == .committed_needs_repair) {
            const failure = result.failure orelse activation.ActivationError.FileSystem;
            const diagnostic = ctx.getDiagnosticContext();
            if (diagnostic.details == null) {
                ctx.setDiagnosticContext(profile_dir, "generation committed; post-commit maintenance is incomplete; rerun activation to repair");
            }
            return mapActivationFailure(ctx, failure, profile_dir, "generation committed but needs post-commit repair");
        }

        var gen_buf: ui.DecimalBuffer = undefined;
        var copied_buf: ui.DecimalBuffer = undefined;
        var unchanged_buf: ui.DecimalBuffer = undefined;
        var differing_buf: ui.DecimalBuffer = undefined;
        var boot_buf: ui.DecimalBuffer = undefined;
        const gen_text = ui.decimal(&gen_buf, gen_num);
        const copied_text = ui.decimal(&copied_buf, result.etc_copied);
        const unchanged_text = ui.decimal(&unchanged_buf, result.etc_skipped);
        const differing_text = ui.decimal(&differing_buf, result.etc_differing);
        const boot_text = ui.decimal(&boot_buf, result.boot_artifacts_staged);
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
        emit.resultSegments(ctx, phase, &segments);
    } else {
        const gen_num = profile.publishNamedGeneration(
            ctx,
            profile_dir,
            store_root,
            installed_packages,
        ) catch |err| {
            ctx.debug("failed to publish profile generation: {}", .{err});
            const diag = ctx.getDiagnosticContext();
            if (diag.details == null) {
                ctx.setDiagnosticContextFmt(profile_dir, "failed to publish profile generation: {s}", .{@errorName(err)});
            }
            return switch (err) {
                profile.ProfileError.PathConflict => error.ConflictingProvision,
                profile.ProfileError.PermissionDenied => error.PermissionDenied,
                profile.ProfileError.OutOfMemory => error.OutOfMemory,
                profile.ProfileError.InvalidStoreLayout, profile.ProfileError.InvalidInput => error.InvalidInput,
                else => error.FileSystem,
            };
        };
        var gen_buf: ui.DecimalBuffer = undefined;
        var count_buf: ui.DecimalBuffer = undefined;
        const gen_text = ui.decimal(&gen_buf, gen_num);
        const count_text = ui.decimal(&count_buf, installed_packages.len);

        const segments = [_]mere.ui.Segment{
            .{ .text = "generation ", .kind = .normal },
            .{ .text = "published", .kind = .success },
            .{ .text = " for '", .kind = .normal },
            .{ .text = prof_name, .kind = .detail },
            .{ .text = "': ", .kind = .normal },
            .{ .text = gen_text, .kind = .detail },
            .{ .text = " (", .kind = .normal },
            .{ .text = count_text, .kind = .detail },
            .{ .text = " packages)", .kind = .normal },
        };
        emit.resultSegments(ctx, phase, &segments);
    }
}

// (removed unused legacy dependency collection helper)
// Helper: install a single package to the store (no activation)
// Returns package info for generation creation
//
// Store Admission Protocol (spec 4.1):
// 1. Verify manifest signature before touching the store (fast-fail)
// 2. Stage in /mere/store/.incoming/<rand>/ (same filesystem for atomic rename)
// 3. Extract payload and validate symlinks
// 4. Atomic rename to final content-addressed path
// 5. Post-admission verification and set read-only permissions
fn installSinglePackageToStore(
    ctx: *Context,
    pkg: *package.Package,
    repo_cache: *RepoCache,
    cache_path: []const u8,
    loaded_keys: []const sign.LoadedKey,
) !generation.PackageEntry {
    const pkg_label = try ctx.allocator.print("{s}-{s}-{d}", .{ pkg.name.?, pkg.version.?, pkg.release.? });
    defer ctx.allocator.free(pkg_label);

    const pkg_id = try ctx.allocator.print("{s}-{s}", .{ pkg.name.?, pkg.version.? });
    defer ctx.allocator.free(pkg_id);

    // === Step 1: Pre-extraction manifest verification (fast-fail) ===
    var preverify = try preVerifyManifest(ctx, repo_cache, cache_path, pkg_id, loaded_keys);
    defer preverify.deinit(ctx.allocator);

    try enforceRepoMetadataBinding(ctx, pkg, &preverify, pkg_id);

    const preverify_install_dir = store.constructStorePath(ctx, preverify.manifest_content_hash, pkg.name.?, pkg.version.?) catch |err| {
        ctx.setDiagnosticContext(cache_path, "failed to construct store path");
        return switch (err) {
            store.StoreError.InvalidInput => error.InvalidInput,
            store.StoreError.OutOfMemory => error.OutOfMemory,
            store.StoreError.PermissionDenied => error.PermissionDenied,
            else => error.FileSystem,
        };
    };
    var keep_preverify_install_dir = false;
    defer if (!keep_preverify_install_dir) ctx.allocator.free(preverify_install_dir);

    const preverify_exists = try storeObjectExists(ctx, preverify_install_dir);

    if (preverify_exists) {
        // Every existing object must be content-verified and finalized
        // before a profile can reference it. Privileged installs harden it
        // for system use; unprivileged installs repair its read-only state.
        try admitExistingStoreObject(ctx, preverify_install_dir, preverify.manifest_content_hash);

        keep_preverify_install_dir = true;

        return generation.PackageEntry{
            .name = try ctx.allocator.dupe(u8, pkg.name.?),
            .version = try ctx.allocator.dupe(u8, pkg.version.?),
            .release = pkg.release.?,
            .arch = try ctx.allocator.dupe(u8, pkg.arch.?),
            .store_path = preverify_install_dir,
            .content_hash = try ctx.allocator.dupe(u8, preverify.manifest_content_hash),
        };
    }

    var staging = try stageAndValidatePayload(ctx, pkg, cache_path, preverify.manifest_content_hash, preverify.parsed.format);
    defer ctx.allocator.free(staging.staging_dir);
    errdefer {
        ctx.allocator.free(staging.install_dir);
        ctx.allocator.free(staging.content_hash);
    }
    // Held across the rename below, so a concurrent sweep cannot mistake
    // in-flight staging for debris.
    defer staging.claim.release();
    // Last, so that it runs first: it needs the path and the claim.
    errdefer ctx.ignore(path.deleteTreeAbsolute(staging.staging_dir), "removing staging after a failed install");

    if (staging.content_exists) {
        ctx.debug("content already exists in store: {s}", .{staging.install_dir});
        ctx.ignore(path.deleteTreeAbsolute(staging.staging_dir), "removing staging for content already in the store");

        try admitExistingStoreObject(ctx, staging.install_dir, staging.content_hash);

        return generation.PackageEntry{
            .name = try ctx.allocator.dupe(u8, pkg.name.?),
            .version = try ctx.allocator.dupe(u8, pkg.version.?),
            .release = pkg.release.?,
            .arch = try ctx.allocator.dupe(u8, pkg.arch.?),
            .store_path = staging.install_dir,
            .content_hash = staging.content_hash,
        };
    }

    const install_id = emit.installStart(ctx, pkg_label);
    errdefer emit.installError(ctx, install_id, pkg_label);

    const store_parent = std.fs.path.dirname(staging.install_dir) orelse {
        return ctx.fail(error.FileSystem, staging.install_dir, "failed to compute store parent path");
    };
    var parent_dir = path.makePathAndOpenDir(store_parent) catch |err| {
        ctx.setDiagnosticContext(staging.install_dir, "failed to create store parent directory");
        return mapInstallFsError(err);
    };
    defer parent_dir.close(path.currentIo());

    try publishStagedStoreObject(ctx, staging.staging_dir, staging.install_dir, staging.content_hash);

    emit.installComplete(ctx, install_id, pkg_label);

    // Return package info for generation creation
    return generation.PackageEntry{
        .name = try ctx.allocator.dupe(u8, pkg.name.?),
        .version = try ctx.allocator.dupe(u8, pkg.version.?),
        .release = pkg.release.?,
        .arch = try ctx.allocator.dupe(u8, pkg.arch.?),
        .store_path = staging.install_dir,
        .content_hash = staging.content_hash,
    };
}

/// Admission boundary, called while holding the store mutation lock. When the
/// publication fails, the caller still owns the staging directory.
fn publishStagedStoreObject(ctx: *Context, staging_dir: []const u8, install_dir: []const u8, content_hash: []const u8) !void {
    // Sync the payload and both parents before reporting successful admission.
    const outcome = publish.publishDirectory(ctx, staging_dir, install_dir, .{
        .mode = .no_replace,
        .checkpoints = .{ .before = .store_before_admission, .after = .store_after_admission },
    }) catch |err| {
        return ctx.failFmt(switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.AccessDenied => error.PermissionDenied,
            else => error.FileSystem,
        }, install_dir, "failed to publish store object: {s}", .{@errorName(err)});
    };
    if (outcome == .exists) {
        // No-replace does not validate the existing object's identity.
        path.deleteTreeAbsolute(staging_dir) catch |err| {
            ctx.debug("failed to remove unused staging directory: {}", .{err});
        };
        try admitExistingStoreObject(ctx, install_dir, content_hash);
    } else {
        try finalizeAdmittedStoreObject(ctx, install_dir, false);
    }
    ctx.debug("package admitted to store: {s}", .{install_dir});
}

const ReadOnlyEntryKind = enum { file, directory };
const ReadOnlyEntryFn = *const fn (?*anyopaque, std.Io.Dir, []const u8, ReadOnlyEntryKind) anyerror!void;

const ReadOnlyOptions = struct {
    context: ?*anyopaque = null,
    apply_fn: ReadOnlyEntryFn = applyReadOnlyEntry,
};

fn removeWriteBitsAndVerify(io: std.Io, handle: anytype) !void {
    const before = try handle.stat(io);
    const mode = before.permissions.toMode();
    if (mode & 0o222 != 0) {
        try handle.setPermissions(io, .fromMode(mode & ~@as(std.posix.mode_t, 0o222)));
    }
    const after = try handle.stat(io);
    if (after.permissions.toMode() & 0o222 != 0) return error.PermissionDenied;
}

fn applyReadOnlyEntry(
    _: ?*anyopaque,
    root: std.Io.Dir,
    rel_path: []const u8,
    kind: ReadOnlyEntryKind,
) !void {
    const io = path.currentIo();
    switch (kind) {
        .file => {
            var file = try root.openFile(io, rel_path, .{ .mode = .read_only });
            defer file.close(io);
            try removeWriteBitsAndVerify(io, file);
        },
        .directory => {
            if (rel_path.len == 0) return removeWriteBitsAndVerify(io, root);
            var dir = try root.openDir(io, rel_path, .{ .iterate = true });
            defer dir.close(io);
            try removeWriteBitsAndVerify(io, dir);
        },
    }
}

fn setDirectoryReadOnlyWithOptions(
    allocator: std.mem.Allocator,
    dir_path: []const u8,
    options: ReadOnlyOptions,
) !void {
    const io = path.currentIo();
    var root = try std.Io.Dir.openDirAbsolute(io, dir_path, .{ .iterate = true });
    defer root.close(io);

    var directory_paths: std.ArrayList([]const u8) = .empty;
    defer {
        for (directory_paths.items) |rel_path| allocator.free(rel_path);
        directory_paths.deinit(allocator);
    }

    var walker = try root.walk(allocator);
    defer walker.deinit();
    while (try walker.next(io)) |entry| switch (entry.kind) {
        .file => try options.apply_fn(options.context, root, entry.path, .file),
        .directory => {
            const rel_path = try allocator.dupe(u8, entry.path);
            directory_paths.append(allocator, rel_path) catch |err| {
                allocator.free(rel_path);
                return err;
            };
        },
        // Symlink modes do not contribute to store identity. Never follow a
        // package symlink while finalizing permissions.
        else => {},
    };

    std.mem.sort([]const u8, directory_paths.items, {}, struct {
        fn depth(rel_path: []const u8) usize {
            return std.mem.count(u8, rel_path, "/");
        }

        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            const a_depth = depth(a);
            const b_depth = depth(b);
            if (a_depth != b_depth) return a_depth > b_depth;
            return std.mem.lessThan(u8, b, a);
        }
    }.lessThan);
    for (directory_paths.items) |rel_path| {
        try options.apply_fn(options.context, root, rel_path, .directory);
    }
    try options.apply_fn(options.context, root, "", .directory);
}

/// Make every regular file and directory recursively non-writable without
/// following symlinks. Success is required before an unprivileged profile may
/// reference the store object.
fn setDirectoryReadOnly(allocator: std.mem.Allocator, dir_path: []const u8) !void {
    try setDirectoryReadOnlyWithOptions(allocator, dir_path, .{});
}

const ParsedManifest = struct {
    data: []u8,
    manifest: manifest.PackageManifestV1,
    format: manifest.Format,

    pub fn deinit(self: *ParsedManifest, allocator: std.mem.Allocator) void {
        allocator.free(self.data);
    }
};

const PreVerifyResult = struct {
    parsed: ParsedManifest,
    manifest_content_hash: []const u8,
    archive_hash: []const u8,
    verifying_fingerprint: []const u8,

    pub fn deinit(self: *PreVerifyResult, allocator: std.mem.Allocator) void {
        self.parsed.deinit(allocator);
        allocator.free(self.manifest_content_hash);
        allocator.free(self.archive_hash);
        allocator.free(self.verifying_fingerprint);
    }
};

const StagingResult = struct {
    staging_dir: []const u8,
    content_hash: []const u8,
    install_dir: []const u8,
    content_exists: bool,
    /// Held until the caller has renamed the staging directory into the store
    /// or deleted it (spec §4.3).
    claim: scratch.Claim,
};

fn mapInstallFsError(err: anyerror) anyerror {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.AccessDenied, error.PermissionDenied, error.ReadOnlyFileSystem => error.PermissionDenied,
        error.NameTooLong, error.BadPathName, error.InvalidUtf8 => error.InvalidInput,
        else => error.FileSystem,
    };
}

fn mapActivationFailure(
    ctx: *Context,
    err: activation.ActivationError,
    fallback_subject: []const u8,
    fallback_details: []const u8,
) anyerror {
    const mapped = mapActivationError(err);
    // Keep activation's own record when it explains this failure, moving it
    // to the mapped error so the command boundary still shows it. A record
    // made for another error is stale and is replaced by the fallback.
    if (ctx.diagnostic_context) |record| {
        if ((record.subject != null or record.details != null) and record.explains(err)) {
            return ctx.remap(err, mapped);
        }
    }
    return ctx.fail(mapped, fallback_subject, fallback_details);
}

fn mapActivationError(err: activation.ActivationError) anyerror {
    return switch (err) {
        activation.ActivationError.OutOfMemory => error.OutOfMemory,
        activation.ActivationError.PermissionDenied => error.PermissionDenied,
        activation.ActivationError.InvalidInput => error.InvalidInput,
        activation.ActivationError.CorruptData,
        activation.ActivationError.ManifestNotFound,
        => error.CorruptData,
        activation.ActivationError.DuplicateEtcTemplate => error.ConflictingProvision,
        activation.ActivationError.GenerationNotFound => error.InvalidInput,
        else => error.FileSystem,
    };
}

test "a refused uninstall does not leave an unactivated generation behind" {
    // Generation 1 runs a service and is current; generation 2 is another
    // generation that is not current. Removing the service is refused at
    // activation, after generation 3 has been created for it.
    var fx = try activation.RollbackFixture.init(&.{"worker"}, &.{});
    defer fx.deinit();
    activation.PolicyHost.list_text = "[[+]     ] worker (pid: 7)\n";
    activation.PolicyHost.status_text = "    State: started\n";

    const empty = [_]generation.PackageEntry{};
    try std.testing.expectError(error.InvalidInput, applyProfileRealization(&fx.env.ctx, "system", &empty, false, .uninstall));

    // The profile is unchanged, and the generation this call created (3) is gone.
    try std.testing.expectEqual(@as(?u32, 1), try fx.current());
    const created = try std.fs.path.join(fx.arena.allocator(), &.{ fx.profile_dir, "gen-3" });
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.accessAbsolute(path.currentIo(), created, .{}));
    const history = try std.fs.path.join(fx.arena.allocator(), &.{ fx.profile_dir, "gen-2" });
    try std.Io.Dir.accessAbsolute(path.currentIo(), history, .{});
}

test "install activation checkpoints discard unactivated generations" {
    var fx = try activation.RollbackFixture.init(&.{}, &.{});
    defer fx.deinit();
    defer fault_injection.clearForTest();

    const empty = [_]generation.PackageEntry{};
    fault_injection.setForTest(.install_before_activation, .fail);
    try std.testing.expectError(error.FileSystem, applyProfileRealization(&fx.env.ctx, "system", &empty, false, .install));
    try mere.errors.expectExplained(&fx.env.ctx, error.FileSystem, .{});

    try std.testing.expectEqual(@as(?u32, 1), try fx.current());
    const created = try std.fs.path.join(fx.arena.allocator(), &.{ fx.profile_dir, "gen-3" });
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.accessAbsolute(path.currentIo(), created, .{}));

    // After activation the new generation is current, so it is kept, and
    // the failure is still explained.
    fx.env.ctx.resetDiagnostics();
    fault_injection.setForTest(.install_after_activation, .fail);
    try std.testing.expectError(error.FileSystem, applyProfileRealization(&fx.env.ctx, "system", &empty, false, .install));
    try mere.errors.expectExplained(&fx.env.ctx, error.FileSystem, .{ .details = "after activating" });
    try std.testing.expectEqual(@as(?u32, 3), try fx.current());
    try std.Io.Dir.accessAbsolute(path.currentIo(), created, .{});
}

test "discardUnactivatedGeneration never removes the current generation" {
    // Activation can fail after the pointer has switched, for example while
    // updating GC roots. The new generation is then current and must stay.
    var fx = try activation.RollbackFixture.init(&.{}, &.{});
    defer fx.deinit();

    discardUnactivatedGeneration(&fx.env.ctx, fx.profile_dir, 1);
    const kept = try std.fs.path.join(fx.arena.allocator(), &.{ fx.profile_dir, "gen-1" });
    try std.Io.Dir.accessAbsolute(path.currentIo(), kept, .{});

    // A generation that is not current is removed.
    discardUnactivatedGeneration(&fx.env.ctx, fx.profile_dir, 2);
    const removed = try std.fs.path.join(fx.arena.allocator(), &.{ fx.profile_dir, "gen-2" });
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.accessAbsolute(path.currentIo(), removed, .{}));
}

test "skipping an unreadable current generation keeps the earlier failure" {
    var fx = try activation.RollbackFixture.init(&.{}, &.{});
    defer fx.deinit();
    const ctx = &fx.env.ctx;
    const io = path.currentIo();
    try fx.env.tmp.dir.deleteFile(io, "mere/profiles/system/current");
    try fx.env.tmp.dir.writeFile(io, .{ .sub_path = "mere/profiles/system/current", .data = "" });
    ctx.recordFailure(error.FileSystem, "earlier", "the failure to report");

    discardUnactivatedGeneration(ctx, fx.profile_dir, 2);
    try mere.errors.expectExplained(ctx, error.FileSystem, .{ .subject = "earlier" });
    // Which generation is current is not known, so nothing was removed.
    try fx.env.tmp.dir.access(io, "mere/profiles/system/gen-2", .{});

    try std.testing.expect(!profileMatchesResolution(ctx, "system", &.{}));
    try mere.errors.expectExplained(ctx, error.FileSystem, .{ .subject = "earlier" });

    try writeResolutionDiff(ctx, "system", &.{}, .install);
    try mere.errors.expectExplained(ctx, error.FileSystem, .{ .subject = "earlier" });
}

test "mapActivationFailure preserves specific lower-level diagnostics and supplies a fallback" {
    var ctx = Context.init(std.testing.allocator, "/test");
    defer ctx.deinit();

    ctx.setDiagnosticContext("/test/etc/service.conf", "permission denied writing /etc template");
    const mapped = mapActivationFailure(&ctx, activation.ActivationError.PermissionDenied, "/test/profile", "failed to activate generation");

    try std.testing.expectEqual(error.PermissionDenied, mapped);
    var diagnostic = ctx.getDiagnosticContext();
    try std.testing.expectEqualStrings("/test/etc/service.conf", diagnostic.subject.?);
    try std.testing.expectEqualStrings("permission denied writing /etc template", diagnostic.details.?);

    ctx.resetDiagnostics();
    ctx.withDiagnosticContext(mere.errors.DiagnosticContext.init().withSubject("/test/store/package"));
    const subject_only_mapped = mapActivationFailure(&ctx, activation.ActivationError.CorruptData, "/test/profile", "failed to activate generation");
    try std.testing.expectEqual(error.CorruptData, subject_only_mapped);
    diagnostic = ctx.getDiagnosticContext();
    try std.testing.expectEqualStrings("/test/store/package", diagnostic.subject.?);
    try std.testing.expect(diagnostic.details == null);

    ctx.resetDiagnostics();
    const fallback_mapped = mapActivationFailure(&ctx, activation.ActivationError.OutOfMemory, "/test/profile", "failed to activate generation");
    try std.testing.expectEqual(error.OutOfMemory, fallback_mapped);
    diagnostic = ctx.getDiagnosticContext();
    try std.testing.expectEqualStrings("/test/profile", diagnostic.subject.?);
    try std.testing.expectEqualStrings("failed to activate generation", diagnostic.details.?);

    // A record activation bound to an error that this mapping renames
    // follows it to the new name.
    ctx.resetDiagnostics();
    ctx.recordFailure(activation.ActivationError.DuplicateEtcTemplate, "/test/etc/a.conf", "two packages provide this template");
    const renamed = mapActivationFailure(&ctx, activation.ActivationError.DuplicateEtcTemplate, "/test/profile", "failed to activate generation");
    try std.testing.expectEqual(error.ConflictingProvision, renamed);
    try mere.errors.expectExplained(&ctx, error.ConflictingProvision, .{ .subject = "/test/etc/a.conf" });

    // A record for a different error is stale and gives way to the fallback.
    ctx.resetDiagnostics();
    ctx.recordFailure(activation.ActivationError.InvalidInput, "/test/unrelated", "an earlier failure");
    const replaced = mapActivationFailure(&ctx, activation.ActivationError.CorruptData, "/test/profile", "failed to activate generation");
    try mere.errors.expectExplained(&ctx, replaced, .{ .subject = "/test/profile" });
}

fn mapGenerationError(err: generation.GenerationError) anyerror {
    return switch (err) {
        generation.GenerationError.OutOfMemory => error.OutOfMemory,
        generation.GenerationError.PermissionDenied => error.PermissionDenied,
        generation.GenerationError.InvalidInput => error.InvalidInput,
        generation.GenerationError.InvalidManifest,
        generation.GenerationError.ParseError,
        => error.InvalidInput,
        else => error.FileSystem,
    };
}

fn preVerifyManifest(
    ctx: *Context,
    repo_cache: *RepoCache,
    cache_path: []const u8,
    pkg_id: []const u8,
    loaded_keys: []const sign.LoadedKey,
) !PreVerifyResult {
    // Partial-extract the newest supported manifest/signature pair and verify
    // it before doing any store operations.
    var verify_temp_dir = try path.createTempDir(ctx, "mere-verify");
    defer verify_temp_dir.cleanup();

    var verify_path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const verify_dir_len = try verify_temp_dir.dir.realPath(path.currentIo(), &verify_path_buf);
    const verify_dir = verify_path_buf[0..verify_dir_len];

    ctx.debug("partial-extracting manifest for pre-verification", .{});
    var format: manifest.Format = .v1;
    for (manifest.formats_newest_first) |candidate| {
        // Absent for every format but the package's own; the probe below decides.
        ctx.ignore(extract.fileInto(ctx, cache_path, verify_dir, candidate.manifestFilename()), "probing for a manifest format");
        const probe_path = try std.fs.path.join(ctx.allocator, &.{ verify_dir, candidate.manifestFilename() });
        defer ctx.allocator.free(probe_path);
        if (path.fileExists(probe_path)) {
            format = candidate;
            break;
        }
    }

    try extract.fileInto(ctx, cache_path, verify_dir, format.manifestFilename());
    try extract.fileInto(ctx, cache_path, verify_dir, format.signatureFilename());

    const manifest_path = try std.fs.path.join(ctx.allocator, &.{ verify_dir, format.manifestFilename() });
    defer ctx.allocator.free(manifest_path);
    const sig_path = try std.fs.path.join(ctx.allocator, &.{ verify_dir, format.signatureFilename() });
    defer ctx.allocator.free(sig_path);

    if (repo_cache.trusted_fingerprints.len == 0) {
        return ctx.fail(error.SignatureInvalid, pkg_id, "no trusted fingerprints configured");
    }

    ctx.debug("verifying manifest signature against {d} trusted fingerprints", .{repo_cache.trusted_fingerprints.len});
    // The verifier says why it failed, for example that the signer's key is
    // not installed. Start without a record, so that whatever is there after
    // a failure is its own.
    const prior_record = ctx.diagnostic_context;
    ctx.diagnostic_context = null;
    const result = sign.verifyManifestWithTrustedFingerprints(ctx, manifest_path, sig_path, format.signatureFormat(), repo_cache.trusted_fingerprints, loaded_keys) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return ctx.failFmt(error.SignatureInvalid, pkg_id, "manifest signature verification failed: {s}", .{ctx.getDiagnosticContext().details orelse @errorName(err)});
    };
    ctx.diagnostic_context = prior_record;
    errdefer ctx.allocator.free(result.verifying_fingerprint);
    ctx.debug("manifest signature verified (pre-extraction)", .{});

    // Decode directly from the bytes that were just verified, rather than
    // re-reading manifest_path from disk a second time (avoids a
    // verify-then-reread TOCTOU window).
    const pkg_manifest = manifest.PackageManifestV1.decodeForSchema(result.manifest_bytes, format.schemaVersion()) catch |err| {
        ctx.allocator.free(result.manifest_bytes);
        return ctx.failFmt(error.InvalidInput, pkg_id, "package manifest failed to decode: {s}", .{@errorName(err)});
    };
    var parsed_manifest = ParsedManifest{
        .data = result.manifest_bytes,
        .manifest = pkg_manifest,
        .format = format,
    };
    errdefer parsed_manifest.deinit(ctx.allocator);

    const manifest_content_hash = try parsed_manifest.manifest.contentHashHex(ctx.allocator);
    const archive_hash = try hash.calculateFileHash(ctx, cache_path);
    ctx.debug("content hash from manifest: {s}", .{manifest_content_hash});
    ctx.debug("archive hash from package file: {s}", .{archive_hash});

    return PreVerifyResult{
        .parsed = parsed_manifest,
        .manifest_content_hash = manifest_content_hash,
        .archive_hash = archive_hash,
        .verifying_fingerprint = result.verifying_fingerprint,
    };
}

fn enforceRepoMetadataBinding(
    ctx: *Context,
    pkg: *const package.Package,
    preverify: *const PreVerifyResult,
    pkg_id: []const u8,
) !void {
    const m = preverify.parsed.manifest;

    if (!std.mem.eql(u8, pkg.name.?, m.name) or
        !std.mem.eql(u8, pkg.version.?, m.version) or
        pkg.release.? != m.release or
        !std.mem.eql(u8, pkg.arch.?, m.arch))
    {
        return ctx.fail(error.CorruptData, pkg_id, "repository metadata does not match package manifest identity");
    }

    if (pkg.content_hash.len != 64 or !std.mem.eql(u8, pkg.content_hash, preverify.manifest_content_hash)) {
        return ctx.fail(error.CorruptData, pkg_id, "repository metadata content hash does not match package manifest");
    }
    if (pkg.archive_hash.len != 64 or !std.mem.eql(u8, pkg.archive_hash, preverify.archive_hash)) {
        return ctx.fail(error.CorruptData, pkg_id, "repository metadata archive hash does not match package file");
    }
}

fn stageAndValidatePayload(
    ctx: *Context,
    pkg: *package.Package,
    cache_path: []const u8,
    manifest_content_hash: []const u8,
    format: manifest.Format,
) !StagingResult {
    // === Step 2: Stage in /mere/store/.incoming/<rand>/ ===
    const store_root = try std.fs.path.join(ctx.allocator, &.{ ctx.root_path, "mere", "store" });
    defer ctx.allocator.free(store_root);
    const incoming_dir = try std.fs.path.join(ctx.allocator, &.{ store_root, ".incoming" });
    defer ctx.allocator.free(incoming_dir);

    // Ensure .incoming directory exists
    path.ensureDirExists(incoming_dir) catch |err| {
        ctx.debug("failed to create .incoming dir: {}", .{err});
        return ctx.fail(mapInstallFsError(err), incoming_dir, "failed to create staging directory");
    };

    // Create unique staging directory
    var rand_buf: [16]u8 = undefined;
    path.currentIo().random(&rand_buf);
    const rand_hex = std.fmt.bytesToHex(rand_buf, .lower);
    const staging_dir = try std.fs.path.join(ctx.allocator, &.{ incoming_dir, &rand_hex });
    errdefer ctx.allocator.free(staging_dir);

    ctx.debug("staging package in: {s}", .{staging_dir});
    path.ensureDirExists(staging_dir) catch |err| {
        ctx.debug("failed to create staging dir: {}", .{err});
        return ctx.fail(mapInstallFsError(err), staging_dir, "failed to create staging directory");
    };
    errdefer ctx.ignore(path.deleteTreeAbsolute(staging_dir), "removing staging after a failed install");

    // Claim it (spec §4.3) so that if this process dies before admission, the
    // half-extracted tree is reclaimable instead of sitting in .incoming/
    // forever. Not inheritable: nothing here execs, and the claim is dropped by
    // the caller once the directory has been renamed away or removed.
    var staging_claim = scratch.claim(ctx.allocator, staging_dir, false) catch |err| {
        return ctx.fail(mapInstallFsError(err), staging_dir, "failed to claim staging directory");
    };
    errdefer staging_claim.release();

    // === Step 3: Extract payload and validate ===
    extract.intoPreservingSpecialBits(ctx, cache_path, staging_dir) catch |err| {
        return ctx.fail(err, cache_path, "failed to extract package to staging directory");
    };
    ctx.debug("package extracted to staging dir", .{});

    // Validate payload symlinks stay within the package boundary (spec #7)
    path_safety.validateStorePayload(ctx, staging_dir) catch |err| {
        ctx.debug("symlink validation failed: {}", .{err});
        const detail = switch (err) {
            path_safety.PathSafetyError.EscapesBoundary => "symlink escapes package boundary",
            path_safety.PathSafetyError.SymlinkLoop => "symlink loop detected",
            path_safety.PathSafetyError.ChainTooDeep => "symlink chain too deep",
            else => "symlink validation failed",
        };
        return ctx.remapOrFail(err, switch (err) {
            path_safety.PathSafetyError.OutOfMemory => error.OutOfMemory,
            path_safety.PathSafetyError.EscapesBoundary => error.SymlinkEscapesBoundary,
            path_safety.PathSafetyError.SymlinkLoop => error.InvalidSymlink,
            path_safety.PathSafetyError.ChainTooDeep => error.InvalidSymlink,
            else => error.FileSystem,
        }, staging_dir, detail);
    };
    ctx.debug("symlink validation passed", .{});

    // Compute content hash from realized payload and canonical package metadata (spec #1/#4)
    var hash_diag: hash.HashDiag = .{};
    defer hash_diag.deinit(ctx.allocator);
    const verification = hash.verifyStoreContent(ctx.allocator, staging_dir, format.storeHashFormat(), manifest_content_hash, &hash_diag) catch |err| {
        const action = hash_diag.action orelse "compute content hash";
        const path_label = hash_diag.path orelse staging_dir;
        const os_err = if (hash_diag.os_error) |oe| @errorName(oe) else "unknown";
        ctx.setDiagnosticContextFmt(staging_dir, "failed to compute content hash from payload and metadata: {s}: {s} ({s})", .{ action, path_label, os_err });
        return switch (err) {
            hash.HashError.OutOfMemory => error.OutOfMemory,
            hash.HashError.PermissionDenied => error.PermissionDenied,
            hash.HashError.InvalidInput => error.InvalidInput,
            else => error.FileSystem,
        };
    };
    switch (verification) {
        .match, .match_transitional => {},
        .mismatch => return ctx.fail(error.CorruptData, staging_dir, if (format == .v1)
            "manifest content hash does not match payload"
        else
            "manifest content hash does not match payload and metadata"),
    }
    const content_hash = try ctx.allocator.dupe(u8, manifest_content_hash);
    errdefer ctx.allocator.free(content_hash);
    ctx.debug("content hash from payload and metadata: {s}", .{content_hash});

    // The hash does not cover the index, which decides what a profile gets.
    if (!try store.projectionIndexMatches(ctx, staging_dir)) {
        return ctx.fail(error.CorruptData, pkg.name.?, "projection.v1 is missing or does not match the package payload");
    }

    const install_dir = store.constructStorePath(ctx, content_hash, pkg.name.?, pkg.version.?) catch |err| {
        ctx.setDiagnosticContext(staging_dir, "failed to construct store path");
        return switch (err) {
            store.StoreError.InvalidInput => error.InvalidInput,
            store.StoreError.OutOfMemory => error.OutOfMemory,
            store.StoreError.PermissionDenied => error.PermissionDenied,
            else => error.FileSystem,
        };
    };
    errdefer ctx.allocator.free(install_dir);
    ctx.debug("content-addressed store path: {s}", .{install_dir});

    const content_exists = try storeObjectExists(ctx, install_dir);

    return StagingResult{
        .staging_dir = staging_dir,
        .content_hash = content_hash,
        .install_dir = install_dir,
        .content_exists = content_exists,
        .claim = staging_claim,
    };
}

/// Admit an object that is already present in the store. Presence is not
/// identity: unless the object is already hardened (verified at first
/// admission and changeable only by root), its content must match
/// `expected_hash` before it is finalized and referenced by a profile. A
/// projection index that does not match that content is replaced.
fn admitExistingStoreObject(
    ctx: *Context,
    install_dir: []const u8,
    expected_hash: []const u8,
) !void {
    // The store lock is held across every step so no other mere mutation can
    // interleave. The lock is reentrant, so the calls below re-acquire it.
    try ctx.acquireStoreLockForMutation();
    defer ctx.releaseStoreLock();

    // Decide before any change: a hardened object is trusted as present, so
    // only an unhardened object needs its content checked.
    const must_verify = store.needsContentVerification(install_dir);

    // Verify before touching the object. A tampered object is rejected here
    // and is never hardened, so it never acquires the trusted state.
    if (must_verify) {
        try verifyExistingObject(ctx, install_dir, expected_hash);
        // The index is derived from the payload, which is now known to be
        // right. It is replaced only here, before the object is finalized.
        if (!try store.projectionIndexMatches(ctx, install_dir)) {
            ctx.debug("replacing the projection index of {s}: it did not match the payload", .{install_dir});
            try store.rewriteProjectionIndex(ctx, install_dir);
        }
    }

    try finalizeAdmittedStoreObject(ctx, install_dir, true);

    if (!must_verify) {
        ctx.debug("existing store object already hardened: {s}", .{install_dir});
        return;
    }

    // An unprivileged store is never hardened: its owner can make the object
    // writable again at any time, so a second check cannot establish more
    // than the first one did. Skipping it avoids hashing the object twice.
    if (!store.isPrivileged()) return;

    // Verify again after hardening. A writer that changed the object between
    // the two checks left it hardened with bad content, which later calls would
    // trust, so a mismatched object is removed before the error is returned.
    // Any other failure (a read error, for example) leaves the content
    // unconfirmed rather than known bad: the object is kept, but its trusted
    // state is withdrawn so the next admission verifies it again.
    reverifyHardenedObject(ctx, install_dir, expected_hash) catch |err| {
        if (err != error.CorruptData) {
            if (store.revokeTrust(ctx, install_dir)) |_| {
                return err;
            } else |revoke_err| {
                // The object could not be returned to the untrusted
                // state, so it must not survive as trusted.
                ctx.debug("removing {s}: its trusted state could not be withdrawn: {s}", .{ install_dir, @errorName(revoke_err) });
            }
        }
        store.removeObject(ctx, install_dir) catch |remove_err| {
            ctx.setDiagnosticContext(install_dir, "store object failed verification after hardening and could not be removed; remove it manually before retrying");
            return remove_err;
        };
        return err;
    };
}

fn reverifyHardenedObject(ctx: *Context, install_dir: []const u8, expected_hash: []const u8) !void {
    fault_injection.hit(.store_reverify_after_harden) catch {
        return ctx.fail(error.FileSystem, install_dir, "injected read failure during verification after hardening");
    };
    try verifyExistingObject(ctx, install_dir, expected_hash);
    if (!try store.projectionIndexMatches(ctx, install_dir)) {
        return ctx.fail(error.CorruptData, install_dir, "projection.v1 changed while the object was being hardened");
    }
}

fn verifyExistingObject(ctx: *Context, install_dir: []const u8, expected_hash: []const u8) !void {
    const outcome = store.verifyObjectContent(ctx, install_dir, expected_hash) catch |err| {
        if (err == error.CorruptData) {
            ctx.setDiagnosticContext(install_dir, "existing store object does not match its expected content hash; refusing to admit it");
        }
        return err;
    };
    ctx.debug("existing store object content verified ({s}): {s}", .{ @tagName(outcome), install_dir });
}

fn finalizeAdmittedStoreObject(
    ctx: *Context,
    install_dir: []const u8,
    existing_only: bool,
) !void {
    if (store.isPrivileged()) {
        // Required hardening failures (ownership, permissions, traversal)
        // are errors; the optional immutable flag is only reported.
        const hardened = store.harden(ctx, install_dir) catch |err| {
            return switch (err) {
                store.StoreError.OutOfMemory => error.OutOfMemory,
                store.StoreError.PermissionDenied => error.PermissionDenied,
                store.StoreError.SymlinkEscapesBoundary => error.SymlinkEscapesBoundary,
                store.StoreError.InvalidInput => error.InvalidInput,
                else => error.FileSystem,
            };
        };
        switch (hardened.immutable) {
            .skipped => ctx.debug("store object hardening skipped by MERE_NO_HARDEN: {s}", .{install_dir}),
            .applied => ctx.debug("store object hardened (root ownership, immutable)", .{}),
            .unsupported => ctx.debug("store object hardened (root ownership, read-only; filesystem has no immutable flag)", .{}),
            .failed => {
                const msg = ctx.allocator.print("store object is root-owned and read-only, but the immutable flag could not be set: {s}", .{install_dir}) catch return error.OutOfMemory;
                defer ctx.allocator.free(msg);
                emit.logLineSeverity(ctx, .install, .warn, msg);
            },
        }
    } else {
        setDirectoryReadOnly(ctx.allocator, install_dir) catch |err| {
            const detail = if (existing_only)
                "existing store object could not be finalized read-only"
            else
                "admitted store object could not be finalized read-only";
            return ctx.fail(mapInstallFsError(err), install_dir, detail);
        };
        ctx.debug("store object finalized read-only", .{});
    }
}
test "multi-repository install uses priority and resolves dependencies across repos" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }
    const ctx = &test_env.ctx;

    // Prepare config and add two repositories with different priorities
    ctx.configuration = config_mod.Config.init(ctx, ctx.allocator);
    defer {
        if (ctx.configuration) |*cfg| {
            cfg.deinit();
        }
        ctx.configuration = null;
    }

    // Create directories for each repo using path helpers
    const repo1_dir = try std.fs.path.join(std.testing.allocator, &.{ test_env.path, "repo1" });
    defer std.testing.allocator.free(repo1_dir);
    const repo2_dir = try std.fs.path.join(std.testing.allocator, &.{ test_env.path, "repo2" });
    defer std.testing.allocator.free(repo2_dir);
    {
        var d1 = try path.makePathAndOpenDir(repo1_dir);
        d1.close(path.currentIo());
        var d2 = try path.makePathAndOpenDir(repo2_dir);
        d2.close(path.currentIo());
    }

    // Place DB files as repo1/repo.db and repo2/repo.db - Repository.init
    // always uses the fixed repo.db/repo.db.sig filenames, regardless of
    // the containing directory's name.
    const db_path1 = try std.fs.path.join(std.testing.allocator, &.{ repo1_dir, "repo.db" });
    defer std.testing.allocator.free(db_path1);
    const db_path2 = try std.fs.path.join(std.testing.allocator, &.{ repo2_dir, "repo.db" });
    defer std.testing.allocator.free(db_path2);
    var f1 = try path.makePathAndOpenFile(db_path1);
    f1.close(path.currentIo());
    var f2 = try path.makePathAndOpenFile(db_path2);
    f2.close(path.currentIo());

    // Generate and save valid keypairs for each repo
    // Generate and save valid keypairs for each repo (declare at outer scope)
    const keypair1 = try sign.generateKeyPair();
    const pub_path1 = try std.fs.path.join(std.testing.allocator, &.{ repo1_dir, "repo1.db.pub" });
    defer std.testing.allocator.free(pub_path1);
    const key_path1 = try std.fs.path.join(std.testing.allocator, &.{ repo1_dir, "repo1.db.key" });
    defer std.testing.allocator.free(key_path1);

    const keypair2 = try sign.generateKeyPair();
    const pub_path2 = try std.fs.path.join(std.testing.allocator, &.{ repo2_dir, "repo2.db.pub" });
    defer std.testing.allocator.free(pub_path2);
    const key_path2 = try std.fs.path.join(std.testing.allocator, &.{ repo2_dir, "repo2.db.key" });
    defer std.testing.allocator.free(key_path2);

    try keypair1.public_key.saveToFile(ctx, pub_path1);
    try keypair1.secret_key.saveToFile(ctx, key_path1);
    try keypair2.public_key.saveToFile(ctx, pub_path2);
    try keypair2.secret_key.saveToFile(ctx, key_path2);

    // Sign the DB files with the corresponding secret keys
    // --- Insert packages and dependencies BEFORE signing the DBs ---

    // Repo1: Insert A and its dependency
    // Initialize repositories
    var repo1 = try Repository.init(ctx, repo1_dir, false);
    defer repo1.deinit();
    var repo2 = try Repository.init(ctx, repo2_dir, false);
    defer repo2.deinit();

    // --- Repo1: A depends on B ---
    // Create dummy package file for A
    const packages_dir1 = try std.fs.path.join(std.testing.allocator, &.{ repo1_dir, "packages" });
    defer std.testing.allocator.free(packages_dir1);
    try path.ensureDirExists(packages_dir1);
    var pkg_a = package.Package.init(ctx);
    pkg_a.name = try ctx.allocator.dupe(u8, "A");
    pkg_a.version = try ctx.allocator.dupe(u8, "1.0.0");
    pkg_a.release = 1;
    pkg_a.arch = try ctx.allocator.dupe(u8, th.host_arch);

    var pkg_a_content_hash: []const u8 = "";
    defer if (pkg_a_content_hash.len > 0) ctx.allocator.free(pkg_a_content_hash);

    var pkg_a_file: []const u8 = "";
    defer if (pkg_a_file.len > 0) ctx.allocator.free(pkg_a_file);

    {
        // Ensure packages_dir1 exists
        try path.ensureDirExists(packages_dir1);

        // Create a temp directory structure for archive.createTar
        const pkg_a_staging = try std.fs.path.join(ctx.allocator, &.{ test_env.path, "pkg_a_staging" });
        defer ctx.allocator.free(pkg_a_staging);
        try path.ensureDirExists(pkg_a_staging);

        // Write file.txt
        const file_txt_path = try std.fs.path.join(ctx.allocator, &.{ pkg_a_staging, "file.txt" });
        defer ctx.allocator.free(file_txt_path);
        var file_txt = try path.makePathAndOpenFile(file_txt_path);
        try file_txt.writeStreamingAll(path.currentIo(), "hello");
        file_txt.close(path.currentIo());

        // Create .mere directory and manifest.v1 binary data
        const mere_dir_path = try std.fs.path.join(ctx.allocator, &.{ pkg_a_staging, manifest.META_DIR });
        defer ctx.allocator.free(mere_dir_path);
        try path.ensureDirExists(mere_dir_path);

        pkg_a_content_hash = try hash.calculateStoreContentHash(ctx.allocator, pkg_a_staging, null);
        var content_hash_bytes: [32]u8 = undefined;
        _ = std.fmt.hexToBytes(&content_hash_bytes, pkg_a_content_hash) catch unreachable;
        const pkg_manifest_a = manifest.PackageManifestV1{
            .schema_version = 1,
            .created_at = 1706745600,
            .release = 1,
            .arch = th.host_arch,
            .name = "A",
            .version = "1.0.0",
            .content_hash = content_hash_bytes,
        };

        // Use writeManifest to create both manifest.v1 and manifest.v1.sig
        const secret_key_a = try sign.SecretKey.loadFromFile(ctx, key_path1);
        try manifest.writeManifest(ctx, pkg_a_staging, &pkg_manifest_a, &secret_key_a.key);
        try writeProjectionForPackageDir(ctx, pkg_a_staging);

        pkg_a.content_hash = try ctx.allocator.dupe(u8, pkg_a_content_hash);
        pkg_a_file = try finalizeTestPackageArchive(ctx, &pkg_a, pkg_a_staging, packages_dir1);
    }
    // Sign the package file for A (use repo1 secret key)
    ctx.signing_key_path = key_path1;
    const sig_a = try sign.signWithResolvedKey(ctx, pkg_a_file, null, null);

    // Duplicate raw signature bytes into allocator-owned buffer for persistence.
    const sig_len = sign.signature_len;
    var sig_buf = try ctx.allocator.alloc(u8, sig_len);
    std.mem.copyForwards(u8, sig_buf, sig_a[0..sig_len]);
    pkg_a.signature = sig_buf[0..sig_len];

    try pkg_a.addDependency("B", package.DependencyType.elf_needed);

    _ = try repo1.db.insertPackageTransaction(&pkg_a, null);
    pkg_a.deinit();

    // --- Repo2: B has no dependencies ---
    // Create dummy package file for B
    const packages_dir2 = try std.fs.path.join(std.testing.allocator, &.{ repo2_dir, "packages" });
    defer std.testing.allocator.free(packages_dir2);
    try path.ensureDirExists(packages_dir2);
    var pkg_b = package.Package.init(ctx);
    pkg_b.name = try ctx.allocator.dupe(u8, "B");
    pkg_b.version = try ctx.allocator.dupe(u8, "1.0.0");
    pkg_b.release = 1;
    pkg_b.arch = try ctx.allocator.dupe(u8, th.host_arch);

    var pkg_b_content_hash: []const u8 = "";
    defer if (pkg_b_content_hash.len > 0) ctx.allocator.free(pkg_b_content_hash);

    var pkg_b_file: []const u8 = "";
    defer if (pkg_b_file.len > 0) ctx.allocator.free(pkg_b_file);

    {
        // Ensure packages_dir2 exists
        try path.ensureDirExists(packages_dir2);

        // Create a temp directory structure for archive.createTar
        const pkg_b_staging = try std.fs.path.join(ctx.allocator, &.{ test_env.path, "pkg_b_staging" });
        defer ctx.allocator.free(pkg_b_staging);
        try path.ensureDirExists(pkg_b_staging);

        // Write file.txt
        const file_txt_path = try std.fs.path.join(ctx.allocator, &.{ pkg_b_staging, "file.txt" });
        defer ctx.allocator.free(file_txt_path);
        var file_txt = try path.makePathAndOpenFile(file_txt_path);
        try file_txt.writeStreamingAll(path.currentIo(), "hello");
        file_txt.close(path.currentIo());

        // Create .mere directory and manifest.v1 binary data
        const mere_dir_path = try std.fs.path.join(ctx.allocator, &.{ pkg_b_staging, manifest.META_DIR });
        defer ctx.allocator.free(mere_dir_path);
        try path.ensureDirExists(mere_dir_path);

        pkg_b_content_hash = try hash.calculateStoreContentHash(ctx.allocator, pkg_b_staging, null);
        var content_hash_bytes: [32]u8 = undefined;
        _ = std.fmt.hexToBytes(&content_hash_bytes, pkg_b_content_hash) catch unreachable;
        const pkg_manifest_b = manifest.PackageManifestV1{
            .schema_version = 1,
            .created_at = 1706745600,
            .release = 1,
            .arch = th.host_arch,
            .name = "B",
            .version = "1.0.0",
            .content_hash = content_hash_bytes,
        };

        // Use writeManifest to create both manifest.v1 and manifest.v1.sig
        const secret_key_b = try sign.SecretKey.loadFromFile(ctx, key_path2);
        try manifest.writeManifest(ctx, pkg_b_staging, &pkg_manifest_b, &secret_key_b.key);
        try writeProjectionForPackageDir(ctx, pkg_b_staging);

        pkg_b.content_hash = try ctx.allocator.dupe(u8, pkg_b_content_hash);
        pkg_b_file = try finalizeTestPackageArchive(ctx, &pkg_b, pkg_b_staging, packages_dir2);
    }
    // Sign the package file for B (use repo2 secret key)
    ctx.signing_key_path = key_path2;
    const sig_b = try sign.signWithResolvedKey(ctx, pkg_b_file, null, null);

    // Duplicate raw signature bytes into allocator-owned buffer for persistence.
    const sig_len_b = sign.signature_len;
    var sig_buf_b = try ctx.allocator.alloc(u8, sig_len_b);
    std.mem.copyForwards(u8, sig_buf_b, sig_b[0..sig_len_b]);
    pkg_b.signature = sig_buf_b[0..sig_len_b];
    _ = try repo2.db.insertPackageTransaction(&pkg_b, null);
    pkg_b.deinit();

    // Now sign the DB files AFTER all writes
    const sig_path1 = try std.fs.path.join(std.testing.allocator, &.{ repo1_dir, "repo.db.sig" });
    defer std.testing.allocator.free(sig_path1);

    // Set the signing key path in the context to use keypair1 and write raw signature bytes
    ctx.signing_key_path = key_path1;
    _ = try sign.writeSignatureFileWithResolver(ctx, db_path1, sig_path1, null, null);

    const sig_path2 = try std.fs.path.join(std.testing.allocator, &.{ repo2_dir, "repo.db.sig" });
    defer std.testing.allocator.free(sig_path2);

    // Set the signing key path in the context to use keypair2 and write raw signature bytes
    ctx.signing_key_path = key_path2;
    _ = try sign.writeSignatureFileWithResolver(ctx, db_path2, sig_path2, null, null);

    // Print expected download source and cache destination for debugging
    // (moved debug logging for cache destination below, after repocache1 is declared)

    // Compute fingerprints for each keypair for trusted_fingerprints config
    const fingerprint1 = try keypair1.public_key.fingerprint(std.testing.allocator);
    defer std.testing.allocator.free(fingerprint1);
    const fingerprint2 = try keypair2.public_key.fingerprint(std.testing.allocator);
    defer std.testing.allocator.free(fingerprint2);

    // Copy the public keys to the user keys directory so verifyWithTrustedFingerprints can find them
    const user_keys_dir = try std.fs.path.join(std.testing.allocator, &.{ test_env.path, ".mere", "keys" });
    defer std.testing.allocator.free(user_keys_dir);
    try path.ensureDirExists(user_keys_dir);

    const user_pub1 = try std.fs.path.join(std.testing.allocator, &.{ user_keys_dir, "repo1.pub" });
    defer std.testing.allocator.free(user_pub1);
    try keypair1.public_key.saveToFile(ctx, user_pub1);

    const user_pub2 = try std.fs.path.join(std.testing.allocator, &.{ user_keys_dir, "repo2.pub" });
    defer std.testing.allocator.free(user_pub2);
    try keypair2.public_key.saveToFile(ctx, user_pub2);

    // Use file:// URLs for repo sync logic
    const repo_url1 = try std.testing.allocator.print("file://{s}", .{repo1_dir});
    defer std.testing.allocator.free(repo_url1);
    const repo_url2 = try std.testing.allocator.print("file://{s}", .{repo2_dir});
    defer std.testing.allocator.free(repo_url2);

    // Build trusted_fingerprints lists for each repo
    var fps1: std.ArrayList([]const u8) = .empty;
    try fps1.append(ctx.allocator, try ctx.allocator.dupe(u8, fingerprint1));

    var fps2: std.ArrayList([]const u8) = .empty;
    try fps2.append(ctx.allocator, try ctx.allocator.dupe(u8, fingerprint2));

    // Repo1: higher priority, contains package A (depends on B)
    try ctx.configuration.?.repos.append(ctx.allocator, config_mod.RepoConfig{
        .name = try ctx.allocator.dupe(u8, "repo1"),
        .url = try ctx.allocator.dupe(u8, repo_url1),
        .priority = 200,
        .trusted_fingerprints = fps1,
    });
    // Repo2: lower priority, contains package B
    try ctx.configuration.?.repos.append(ctx.allocator, config_mod.RepoConfig{
        .name = try ctx.allocator.dupe(u8, "repo2"),
        .url = try ctx.allocator.dupe(u8, repo_url2),
        .priority = 100,
        .trusted_fingerprints = fps2,
    });

    // Insert packages and dependencies with real signatures

    // Create RepoCache objects from the repo configs
    var repocache1 = try RepoCache.fromConfig(ctx, &ctx.configuration.?.repos.items[0]);
    defer repocache1.deinit();
    var http_client = try download.HttpTransferClient.init(ctx, "mere");
    defer download.HttpTransferClient.cleanupFn(ctx, http_client);
    const client = http_client.client();
    var loaded_keys = try sign.loadAllKeys(ctx);
    defer {
        for (loaded_keys.items) |*key| key.deinit(ctx.allocator);
        loaded_keys.deinit(ctx.allocator);
    }
    try repocache1.sync(client, .{}, loaded_keys.items); // Sync BEFORE initializing the repository
    try repocache1.ensureRepository(loaded_keys.items);

    var repocache2 = try RepoCache.fromConfig(ctx, &ctx.configuration.?.repos.items[1]);
    defer repocache2.deinit();
    try repocache2.sync(client, .{}, loaded_keys.items); // Sync BEFORE initializing the repository
    try repocache2.ensureRepository(loaded_keys.items);

    var repocaches = [_]*RepoCache{ &repocache1, &repocache2 };

    // Print expected cache destination for A after repocache1 is declared
    const cache_dir1 = try repocache1.archiveCacheDir();
    defer ctx.allocator.free(cache_dir1);
    const pkg_a_canon = try ctx.allocator.print("A-1.0.0-1-{s}-{s}.pkg.tar.zst", .{ th.host_arch, pkg_a.archive_hash });
    defer ctx.allocator.free(pkg_a_canon);
    const cache_path_a = try std.fs.path.join(ctx.allocator, &.{ cache_dir1, pkg_a_canon });
    defer ctx.allocator.free(cache_path_a);

    const single = [_][]const u8{"A"};
    try installPackagesToProfile(ctx, &repocaches, single[0..], client, false, false, null, null);
}

test "resolveInstallPlan batches multiple roots and deduplicates shared dependency" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }
    const ctx = &test_env.ctx;

    const repo_url = try ctx.allocator.print("file://{s}/repo", .{test_env.path});
    defer ctx.allocator.free(repo_url);
    var repocache = try RepoCache.init(ctx, "plan-batch", repo_url, &[_][]const u8{}, 100);
    defer repocache.deinit();
    // Initialize read-write for test (need to create schema and insert data)
    repocache.repository = try Repository.init(repocache.ctx, repocache.cache_dir, false);

    var pkg_a = package.Package.init(ctx);
    defer pkg_a.deinit();
    pkg_a.name = try ctx.allocator.dupe(u8, "A");
    pkg_a.version = try ctx.allocator.dupe(u8, "1.0.0");
    pkg_a.release = 1;
    pkg_a.arch = try ctx.allocator.dupe(u8, th.host_arch);
    pkg_a.signature = try ctx.allocator.dupe(u8, "sig-a");
    pkg_a.content_hash = try ctx.allocator.dupe(u8, "hash-a");
    pkg_a.archive_hash = try ctx.allocator.dupe(u8, repeat("a", 64));
    try pkg_a.addDependency("C", package.DependencyType.elf_needed);
    _ = try repocache.repository.?.db.insertPackageTransaction(&pkg_a, null);

    var pkg_b = package.Package.init(ctx);
    defer pkg_b.deinit();
    pkg_b.name = try ctx.allocator.dupe(u8, "B");
    pkg_b.version = try ctx.allocator.dupe(u8, "1.0.0");
    pkg_b.release = 1;
    pkg_b.arch = try ctx.allocator.dupe(u8, th.host_arch);
    pkg_b.signature = try ctx.allocator.dupe(u8, "sig-b");
    pkg_b.content_hash = try ctx.allocator.dupe(u8, "hash-b");
    pkg_b.archive_hash = try ctx.allocator.dupe(u8, repeat("b", 64));
    try pkg_b.addDependency("C", package.DependencyType.elf_needed);
    _ = try repocache.repository.?.db.insertPackageTransaction(&pkg_b, null);

    var pkg_c = package.Package.init(ctx);
    defer pkg_c.deinit();
    pkg_c.name = try ctx.allocator.dupe(u8, "C");
    pkg_c.version = try ctx.allocator.dupe(u8, "1.0.0");
    pkg_c.release = 1;
    pkg_c.arch = try ctx.allocator.dupe(u8, th.host_arch);
    pkg_c.signature = try ctx.allocator.dupe(u8, "sig-c");
    pkg_c.content_hash = try ctx.allocator.dupe(u8, "hash-c");
    pkg_c.archive_hash = try ctx.allocator.dupe(u8, repeat("c", 64));
    _ = try repocache.repository.?.db.insertPackageTransaction(&pkg_c, null);

    var repocaches = [_]*RepoCache{&repocache};
    const roots = [_]resolver.Requirement{
        .{ .name = "A", .constraint_expr = null },
        .{ .name = "B", .constraint_expr = null },
    };

    var arena = std.heap.ArenaAllocator.init(ctx.allocator);
    defer arena.deinit();
    const arena_allocator = arena.allocator();

    var plan = try resolveInstallPlan(ctx, &repocaches, &roots, &.{}, arena_allocator);
    defer plan.resolution.deinit();

    // A + B + shared C should resolve once each in one combined plan.
    try std.testing.expectEqual(@as(usize, 3), plan.resolution.packages.len);

    var has_a = false;
    var has_b = false;
    var has_c = false;
    for (plan.resolution.packages) |resolved| {
        const name = resolved.pkg.name.?;
        if (std.mem.eql(u8, name, "A")) has_a = true;
        if (std.mem.eql(u8, name, "B")) has_b = true;
        if (std.mem.eql(u8, name, "C")) has_c = true;
    }
    try std.testing.expect(has_a);
    try std.testing.expect(has_b);
    try std.testing.expect(has_c);

    var idx_a: ?usize = null;
    var idx_b: ?usize = null;
    var idx_c: ?usize = null;
    for (plan.sorted, 0..) |resolved, idx| {
        const name = resolved.pkg.name.?;
        if (std.mem.eql(u8, name, "A")) idx_a = idx;
        if (std.mem.eql(u8, name, "B")) idx_b = idx;
        if (std.mem.eql(u8, name, "C")) idx_c = idx;
    }
    try std.testing.expect(idx_a != null and idx_b != null and idx_c != null);
    try std.testing.expect(idx_c.? < idx_a.?);
    try std.testing.expect(idx_c.? < idx_b.?);
}

test "buildProfileResolverRequirements orders explicit roots before existing requested roots" {
    const allocator = std.testing.allocator;

    var install_requirements: std.ArrayList(InstallRootRequirement) = .empty;
    defer deinitInstallRootRequirements(allocator, &install_requirements);
    try install_requirements.append(allocator, .{
        .name = try allocator.dupe(u8, "X"),
        .constraint_expr = null,
    });

    var requested_packages: std.ArrayList(RequestedPackage) = .empty;
    defer {
        for (requested_packages.items) |*pkg| pkg.deinit(allocator);
        requested_packages.deinit(allocator);
    }
    try requested_packages.append(allocator, .{
        .name = try allocator.dupe(u8, "A"),
        .constraint_expr = null,
    });
    try requested_packages.append(allocator, .{
        .name = try allocator.dupe(u8, "X"),
        .constraint_expr = null,
    });

    const requirements = try buildProfileResolverRequirements(
        allocator,
        install_requirements.items,
        requested_packages.items,
    );
    defer allocator.free(requirements);

    try std.testing.expectEqual(@as(usize, 2), requirements.len);
    try std.testing.expectEqualStrings("X", requirements[0].name);
    try std.testing.expectEqualStrings("A", requirements[1].name);
}

test "upgrade targeting holds unrelated requested roots" {
    var selections = [_]resolver.PreferredSelection{
        .{ .name = "app", .version = "1", .release = 1, .arch = "x86_64", .content_hash = "a" },
        .{ .name = "tool", .version = "1", .release = 1, .arch = "x86_64", .content_hash = "b" },
        .{ .name = "dependency", .version = "1", .release = 1, .arch = "x86_64", .content_hash = "c" },
    };
    var state = PreferredSelectionsState{
        .allocator = std.testing.allocator,
        .selections = selections[0..],
    };
    const roots = [_]RequestedPackage{
        .{ .name = "app", .constraint_expr = ">=1" },
        .{ .name = "tool", .constraint_expr = null },
    };
    const targets = [_][]const u8{"app"};

    state.setUpgradeTargets(&roots, &targets);

    try std.testing.expect(selections[0].allow_upgrade);
    try std.testing.expect(!selections[1].allow_upgrade);
    try std.testing.expect(!selections[2].allow_upgrade);
}

test "a profile spec's constraint reaches the resolver when it names no version" {
    const allocator = std.testing.allocator;
    const specs = [_]generation.PackageSpec{
        .{ .name = "tool", .constraint_expr = ">=2,<3" },
        .{ .name = "pinned", .version = "1.4.0", .constraint_expr = ">=1" },
        .{ .name = "loose" },
    };
    var requirements = try specsToInstallRequirements(allocator, &specs);
    defer deinitInstallRootRequirements(allocator, &requirements);

    const resolved = try buildProfileResolverRequirements(allocator, requirements.items, &.{});
    defer allocator.free(resolved);

    try std.testing.expectEqualStrings(">=2,<3", resolved[0].constraint_expr.?);
    // An explicit version still selects exactly that version.
    try std.testing.expectEqualStrings("==1.4.0", resolved[1].constraint_expr.?);
    try std.testing.expectEqual(@as(?[]const u8, null), resolved[2].constraint_expr);
    try std.testing.expectEqualStrings(">=2,<3", requirements.items[0].intent_constraint.?);
}

test "unconstrained repeat install preserves the persisted root constraint" {
    const allocator = std.testing.allocator;
    const install_requirements = [_]InstallRootRequirement{
        .{ .name = "tool", .constraint_expr = null, .intent_constraint = null },
    };
    const requested_packages = [_]RequestedPackage{
        .{ .name = "tool", .constraint_expr = ">=2,<3" },
    };

    const requirements = try buildProfileResolverRequirements(allocator, &install_requirements, &requested_packages);
    defer allocator.free(requirements);

    try std.testing.expectEqual(@as(usize, 1), requirements.len);
    try std.testing.expectEqualStrings(">=2,<3", requirements[0].constraint_expr.?);
}

test "profile requirements keep exact dependency specs without promoting them" {
    const allocator = std.testing.allocator;
    const install_requirements = [_]InstallRootRequirement{
        .{ .name = "app", .content_hash = "app-hash", .requested = true, .intent_constraint = ">=1" },
        .{ .name = "lib", .content_hash = "lib-hash", .requested = false },
    };
    const requested_packages = [_]RequestedPackage{
        .{ .name = "app", .constraint_expr = ">=1" },
    };

    const requirements = try buildProfileResolverRequirements(allocator, &install_requirements, &requested_packages);
    defer allocator.free(requirements);

    try std.testing.expectEqual(@as(usize, 2), requirements.len);
    try std.testing.expectEqualStrings("app-hash", requirements[0].content_hash.?);
    try std.testing.expectEqualStrings("lib-hash", requirements[1].content_hash.?);
}

test "install targeting holds unrelated current selections" {
    var selections = [_]resolver.PreferredSelection{
        .{ .name = "app", .version = "1", .release = 1, .arch = "x86_64", .content_hash = "a" },
        .{ .name = "tool", .version = "1", .release = 1, .arch = "x86_64", .content_hash = "b" },
        .{ .name = "lib", .version = "1", .release = 1, .arch = "x86_64", .content_hash = "c" },
    };
    var state = PreferredSelectionsState{
        .allocator = std.testing.allocator,
        .selections = selections[0..],
    };
    const requirements = [_]InstallRootRequirement{.{ .name = "app" }};

    state.setInstallTargets(&requirements);

    try std.testing.expect(selections[0].allow_upgrade);
    try std.testing.expect(!selections[1].allow_upgrade);
    try std.testing.expect(!selections[2].allow_upgrade);
}

/// Assert a profile entry exists and is backed by a real store object.
///
/// Profile symlinks target the *logical* store path (/mere/store/...), which
/// only resolves where the mere directory is mounted at /mere (inside a build or
/// shell namespace, or on a booted system) — not on the host under a test root.
/// So we readlink the entry (which does not follow the link), confirm it points
/// into the logical store, then confirm the backing object exists at its physical
/// {root}/mere/store location.
fn expectProfileEntryBacked(ctx: *Context, link_path: []const u8) !void {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try std.Io.Dir.readLinkAbsolute(path.currentIo(), link_path, &buf);
    const target = buf[0..n];
    try std.testing.expect(std.mem.startsWith(u8, target, "/mere/store/"));

    const physical = try std.fs.path.join(ctx.allocator, &.{ ctx.root_path, target[1..] });
    defer ctx.allocator.free(physical);
    try std.Io.Dir.accessAbsolute(path.currentIo(), physical, .{});
}

/// Assert a profile entry does not exist at all (no symlink present).
fn expectProfileEntryAbsent(link_path: []const u8) !void {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    try std.testing.expectError(
        error.FileNotFound,
        std.Io.Dir.readLinkAbsolute(path.currentIo(), link_path, &buf),
    );
}

test "integration: full install pipeline publishes a named profile generation" {
    // This test verifies the complete install pipeline:
    // 1. Config loading (simulated)
    // 2. RepoCache sync
    // 3. Dependency resolution across repos
    // 4. Package download and extraction
    // 5. Store placement with content-addressed paths
    // 6. Named-profile generation publish with profile.kdl
    // 7. Profile symlink tree building
    // 8. No generation activation state for named profiles

    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }
    const ctx = &test_env.ctx;

    // Prepare config
    ctx.configuration = config_mod.Config.init(ctx, ctx.allocator);
    defer {
        if (ctx.configuration) |*cfg| {
            cfg.deinit();
        }
        ctx.configuration = null;
    }

    // Create repo directory
    const repo_dir = try std.fs.path.join(std.testing.allocator, &.{ test_env.path, "repo" });
    defer std.testing.allocator.free(repo_dir);
    {
        var d = try path.makePathAndOpenDir(repo_dir);
        d.close(path.currentIo());
    }

    // Create DB file
    const db_file = "repo.db";
    const db_path = try std.fs.path.join(std.testing.allocator, &.{ repo_dir, db_file });
    defer std.testing.allocator.free(db_path);
    var f = try path.makePathAndOpenFile(db_path);
    f.close(path.currentIo());

    // Generate keypair
    const keypair = try sign.generateKeyPair();
    const pub_path = try std.fs.path.join(std.testing.allocator, &.{ repo_dir, "repo.db.pub" });
    defer std.testing.allocator.free(pub_path);
    const key_path = try std.fs.path.join(std.testing.allocator, &.{ repo_dir, "repo.db.key" });
    defer std.testing.allocator.free(key_path);
    try keypair.public_key.saveToFile(ctx, pub_path);
    try keypair.secret_key.saveToFile(ctx, key_path);

    // Initialize repository
    var repo = try Repository.init(ctx, repo_dir, false);
    defer repo.deinit();

    // Create packages directory
    const packages_dir = try std.fs.path.join(std.testing.allocator, &.{ repo_dir, "packages" });
    defer std.testing.allocator.free(packages_dir);
    try path.ensureDirExists(packages_dir);

    // Create package A (depends on B)
    var pkg_a = package.Package.init(ctx);
    pkg_a.name = try ctx.allocator.dupe(u8, "pkgA");
    pkg_a.version = try ctx.allocator.dupe(u8, "1.0.0");
    pkg_a.release = 1;
    pkg_a.arch = try ctx.allocator.dupe(u8, th.host_arch);

    var pkg_a_file: []const u8 = "";
    defer if (pkg_a_file.len > 0) ctx.allocator.free(pkg_a_file);

    // Create staging dir for package A with actual content
    const pkg_a_staging = try std.fs.path.join(ctx.allocator, &.{ test_env.path, "pkg_a_staging" });
    defer ctx.allocator.free(pkg_a_staging);
    try path.ensureDirExists(pkg_a_staging);

    // Create usr/bin directory structure
    const usr_bin_path = try std.fs.path.join(ctx.allocator, &.{ pkg_a_staging, "usr", "bin" });
    defer ctx.allocator.free(usr_bin_path);
    try path.ensureDirExists(usr_bin_path);

    // Create a binary file
    const bin_file_path = try std.fs.path.join(ctx.allocator, &.{ usr_bin_path, "hello-a" });
    defer ctx.allocator.free(bin_file_path);
    var bin_file = try path.makePathAndOpenFile(bin_file_path);
    try bin_file.writeStreamingAll(path.currentIo(), "#!/bin/sh\necho Hello from A\n");
    bin_file.close(path.currentIo());

    // Compute actual content hash for A
    const content_hash_a = try hash.calculateStoreContentHash(ctx.allocator, pkg_a_staging, null);
    defer ctx.allocator.free(content_hash_a);

    // Create manifest.v1 for A
    const mere_dir_a = try std.fs.path.join(ctx.allocator, &.{ pkg_a_staging, manifest.META_DIR });
    defer ctx.allocator.free(mere_dir_a);
    try path.ensureDirExists(mere_dir_a);

    var content_hash_bytes_a: [32]u8 = undefined;
    _ = std.fmt.hexToBytes(&content_hash_bytes_a, content_hash_a) catch unreachable;
    const pkg_manifest_a = manifest.PackageManifestV1{
        .schema_version = 1,
        .created_at = 1706745600,
        .release = 1,
        .arch = th.host_arch,
        .name = "pkgA",
        .version = "1.0.0",
        .content_hash = content_hash_bytes_a,
    };

    // Use writeManifest to create both manifest.v1 and manifest.v1.sig
    const secret_key_a = try sign.SecretKey.loadFromFile(ctx, key_path);
    try manifest.writeManifest(ctx, pkg_a_staging, &pkg_manifest_a, &secret_key_a.key);
    try writeProjectionForPackageDir(ctx, pkg_a_staging);

    pkg_a.content_hash = try ctx.allocator.dupe(u8, content_hash_a);
    pkg_a_file = try finalizeTestPackageArchive(ctx, &pkg_a, pkg_a_staging, packages_dir);

    // Sign package A
    ctx.signing_key_path = key_path;
    const sig_a = try sign.signWithResolvedKey(ctx, pkg_a_file, null, null);
    const sig_len = sign.signature_len;
    var sig_buf_a = try ctx.allocator.alloc(u8, sig_len);
    std.mem.copyForwards(u8, sig_buf_a, sig_a[0..sig_len]);
    pkg_a.signature = sig_buf_a[0..sig_len];
    try pkg_a.addDependency("pkgB", package.DependencyType.elf_needed);
    _ = try repo.db.insertPackageTransaction(&pkg_a, null);
    pkg_a.deinit();

    // Create package B (no dependencies)
    var pkg_b = package.Package.init(ctx);
    pkg_b.name = try ctx.allocator.dupe(u8, "pkgB");
    pkg_b.version = try ctx.allocator.dupe(u8, "2.0.0");
    pkg_b.release = 1;
    pkg_b.arch = try ctx.allocator.dupe(u8, th.host_arch);

    var pkg_b_file: []const u8 = "";
    defer if (pkg_b_file.len > 0) ctx.allocator.free(pkg_b_file);

    // Create staging dir for package B
    const pkg_b_staging = try std.fs.path.join(ctx.allocator, &.{ test_env.path, "pkg_b_staging" });
    defer ctx.allocator.free(pkg_b_staging);
    try path.ensureDirExists(pkg_b_staging);

    // Create usr/lib directory structure
    const usr_lib_path = try std.fs.path.join(ctx.allocator, &.{ pkg_b_staging, "usr", "lib" });
    defer ctx.allocator.free(usr_lib_path);
    try path.ensureDirExists(usr_lib_path);

    // Create a library file
    const lib_file_path = try std.fs.path.join(ctx.allocator, &.{ usr_lib_path, "libhello.so" });
    defer ctx.allocator.free(lib_file_path);
    var lib_file = try path.makePathAndOpenFile(lib_file_path);
    try lib_file.writeStreamingAll(path.currentIo(), "fake shared library content");
    lib_file.close(path.currentIo());

    // Compute actual content hash for B
    const content_hash_b = try hash.calculateStoreContentHash(ctx.allocator, pkg_b_staging, null);
    defer ctx.allocator.free(content_hash_b);

    // Create manifest.v1 for B
    const mere_dir_b = try std.fs.path.join(ctx.allocator, &.{ pkg_b_staging, manifest.META_DIR });
    defer ctx.allocator.free(mere_dir_b);
    try path.ensureDirExists(mere_dir_b);

    var content_hash_bytes_b: [32]u8 = undefined;
    _ = std.fmt.hexToBytes(&content_hash_bytes_b, content_hash_b) catch unreachable;
    const pkg_manifest_b = manifest.PackageManifestV1{
        .schema_version = 1,
        .created_at = 1706745600,
        .release = 1,
        .arch = th.host_arch,
        .name = "pkgB",
        .version = "2.0.0",
        .content_hash = content_hash_bytes_b,
    };

    // Use writeManifest to create both manifest.v1 and manifest.v1.sig
    const secret_key_b = try sign.SecretKey.loadFromFile(ctx, key_path);
    try manifest.writeManifest(ctx, pkg_b_staging, &pkg_manifest_b, &secret_key_b.key);
    try writeProjectionForPackageDir(ctx, pkg_b_staging);

    pkg_b.content_hash = try ctx.allocator.dupe(u8, content_hash_b);
    pkg_b_file = try finalizeTestPackageArchive(ctx, &pkg_b, pkg_b_staging, packages_dir);

    // Sign package B
    const sig_b = try sign.signWithResolvedKey(ctx, pkg_b_file, null, null);
    var sig_buf_b = try ctx.allocator.alloc(u8, sig_len);
    std.mem.copyForwards(u8, sig_buf_b, sig_b[0..sig_len]);
    pkg_b.signature = sig_buf_b[0..sig_len];
    _ = try repo.db.insertPackageTransaction(&pkg_b, null);
    pkg_b.deinit();

    // Sign the database
    const sig_path = try std.fs.path.join(std.testing.allocator, &.{ repo_dir, "repo.db.sig" });
    defer std.testing.allocator.free(sig_path);
    _ = try sign.writeSignatureFileWithResolver(ctx, db_path, sig_path, null, null);

    // Compute fingerprint and add to trusted list
    const fingerprint = try keypair.public_key.fingerprint(std.testing.allocator);
    defer std.testing.allocator.free(fingerprint);

    // Copy public key to user keys directory
    const user_keys_dir = try std.fs.path.join(std.testing.allocator, &.{ test_env.path, ".mere", "keys" });
    defer std.testing.allocator.free(user_keys_dir);
    try path.ensureDirExists(user_keys_dir);
    const user_pub = try std.fs.path.join(std.testing.allocator, &.{ user_keys_dir, "repo.pub" });
    defer std.testing.allocator.free(user_pub);
    try keypair.public_key.saveToFile(ctx, user_pub);

    // Use file:// URL
    const repo_url = try std.testing.allocator.print("file://{s}", .{repo_dir});
    defer std.testing.allocator.free(repo_url);

    // Build trusted fingerprints list
    var fps: std.ArrayList([]const u8) = .empty;
    try fps.append(ctx.allocator, try ctx.allocator.dupe(u8, fingerprint));

    // Add repo to config
    try ctx.configuration.?.repos.append(ctx.allocator, config_mod.RepoConfig{
        .name = try ctx.allocator.dupe(u8, "repo"),
        .url = try ctx.allocator.dupe(u8, repo_url),
        .priority = 100,
        .trusted_fingerprints = fps,
    });

    // Create RepoCache and sync
    var repocache = try RepoCache.fromConfig(ctx, &ctx.configuration.?.repos.items[0]);
    defer repocache.deinit();
    var http_client = try download.HttpTransferClient.init(ctx, "mere");
    defer download.HttpTransferClient.cleanupFn(ctx, http_client);
    const client = http_client.client();
    var loaded_keys = try sign.loadAllKeys(ctx);
    defer {
        for (loaded_keys.items) |*key| key.deinit(ctx.allocator);
        loaded_keys.deinit(ctx.allocator);
    }
    try repocache.sync(client, .{}, loaded_keys.items);
    try repocache.ensureRepository(loaded_keys.items);

    var repocaches = [_]*RepoCache{&repocache};

    // ========================================
    // INSTALL WITH PROFILE (the key difference from existing tests)
    // ========================================
    const profile_name = "testprofile";
    const single = [_][]const u8{"pkgA"};
    try installPackagesToProfile(ctx, &repocaches, single[0..], client, false, false, profile_name, null);

    // ========================================
    // VERIFICATION: Check all pipeline outputs
    // ========================================

    // 1. Verify store paths exist for both packages
    const store_path_a = try store.constructStorePath(ctx, content_hash_a, "pkgA", "1.0.0");
    defer ctx.allocator.free(store_path_a);
    try std.Io.Dir.accessAbsolute(path.currentIo(), store_path_a, .{});

    const store_path_b = try store.constructStorePath(ctx, content_hash_b, "pkgB", "2.0.0");
    defer ctx.allocator.free(store_path_b);
    try std.Io.Dir.accessAbsolute(path.currentIo(), store_path_b, .{});

    // 2. Verify the named profile's root link resolves
    const profile_dir = try std.fs.path.join(ctx.allocator, &.{ test_env.path, "mere", "profiles", profile_name });
    defer ctx.allocator.free(profile_dir);
    const root_dir = try profile.getRootPath(ctx.allocator, profile_dir);
    defer ctx.allocator.free(root_dir);
    try std.Io.Dir.accessAbsolute(path.currentIo(), root_dir, .{});

    // 3. Verify profile.kdl exists in root
    const manifest_json_path = try std.fs.path.join(ctx.allocator, &.{ root_dir, "profile.kdl" });
    defer ctx.allocator.free(manifest_json_path);
    try std.Io.Dir.accessAbsolute(path.currentIo(), manifest_json_path, .{});

    // 4. Verify profile.kdl contains correct packages
    const manifest_content = try std.Io.Dir.readFileAlloc(std.Io.Dir.cwd(), path.currentIo(), manifest_json_path, ctx.allocator, .limited(1024 * 1024));
    defer ctx.allocator.free(manifest_content);

    // Check that both packages are mentioned in manifest
    try std.testing.expect(std.mem.indexOf(u8, manifest_content, "pkgA") != null);
    try std.testing.expect(std.mem.indexOf(u8, manifest_content, "pkgB") != null);
    try std.testing.expect(std.mem.indexOf(u8, manifest_content, "1.0.0") != null);
    try std.testing.expect(std.mem.indexOf(u8, manifest_content, "2.0.0") != null);

    // 5. Verify profile symlink tree exists
    const profile_usr_bin = try std.fs.path.join(ctx.allocator, &.{ root_dir, "usr", "bin" });
    defer ctx.allocator.free(profile_usr_bin);
    try std.Io.Dir.accessAbsolute(path.currentIo(), profile_usr_bin, .{});

    const profile_usr_lib = try std.fs.path.join(ctx.allocator, &.{ root_dir, "usr", "lib" });
    defer ctx.allocator.free(profile_usr_lib);
    try std.Io.Dir.accessAbsolute(path.currentIo(), profile_usr_lib, .{});

    // 6. Verify specific files are symlinked in profile
    const profile_hello_a = try std.fs.path.join(ctx.allocator, &.{ profile_usr_bin, "hello-a" });
    defer ctx.allocator.free(profile_hello_a);
    try expectProfileEntryBacked(ctx, profile_hello_a);

    const profile_libhello = try std.fs.path.join(ctx.allocator, &.{ profile_usr_lib, "libhello.so" });
    defer ctx.allocator.free(profile_libhello);
    try expectProfileEntryBacked(ctx, profile_libhello);

    // 7. The named profile's first generation is current; the paths above
    // resolved through the root compatibility link to it.
    try std.testing.expectEqual(@as(?u32, 1), try generation.getCurrentGeneration(ctx, profile_dir));
}

test "integration: named profile lifecycle adds generations additively" {
    // This test verifies the named-profile lifecycle:
    // 1. Install pkgA → publish generation 1
    // 2. Install pkgC → publish generation 2 with the additive package set
    // 3. Verify the current generation contains both installations
    // 4. Verify generation 1 is kept to roll back to

    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }
    const ctx = &test_env.ctx;

    // Prepare config
    ctx.configuration = config_mod.Config.init(ctx, ctx.allocator);
    defer {
        if (ctx.configuration) |*cfg| {
            cfg.deinit();
        }
        ctx.configuration = null;
    }

    // Create repo directory
    const repo_dir = try std.fs.path.join(std.testing.allocator, &.{ test_env.path, "repo" });
    defer std.testing.allocator.free(repo_dir);
    {
        var d = try path.makePathAndOpenDir(repo_dir);
        d.close(path.currentIo());
    }

    // Create DB file
    const db_path = try std.fs.path.join(std.testing.allocator, &.{ repo_dir, "repo.db" });
    defer std.testing.allocator.free(db_path);
    var f = try path.makePathAndOpenFile(db_path);
    f.close(path.currentIo());

    // Generate keypair
    const keypair = try sign.generateKeyPair();
    const pub_path = try std.fs.path.join(std.testing.allocator, &.{ repo_dir, "repo.db.pub" });
    defer std.testing.allocator.free(pub_path);
    const key_path = try std.fs.path.join(std.testing.allocator, &.{ repo_dir, "repo.db.key" });
    defer std.testing.allocator.free(key_path);
    try keypair.public_key.saveToFile(ctx, pub_path);
    try keypair.secret_key.saveToFile(ctx, key_path);

    // Initialize repository
    var repo = try Repository.init(ctx, repo_dir, false);
    defer repo.deinit();

    // Create packages directory
    const packages_dir = try std.fs.path.join(std.testing.allocator, &.{ repo_dir, "packages" });
    defer std.testing.allocator.free(packages_dir);
    try path.ensureDirExists(packages_dir);

    // Create package A (will be in the initial root)
    var pkg_a = package.Package.init(ctx);
    pkg_a.name = try ctx.allocator.dupe(u8, "pkgA");
    pkg_a.version = try ctx.allocator.dupe(u8, "1.0.0");
    pkg_a.release = 1;
    pkg_a.arch = try ctx.allocator.dupe(u8, th.host_arch);

    var pkg_a_file: []const u8 = "";
    defer if (pkg_a_file.len > 0) ctx.allocator.free(pkg_a_file);

    // Create staging dir for package A
    const pkg_a_staging = try std.fs.path.join(ctx.allocator, &.{ test_env.path, "pkg_a_staging" });
    defer ctx.allocator.free(pkg_a_staging);
    try path.ensureDirExists(pkg_a_staging);

    // Create usr/bin/tool-a
    const usr_bin_a = try std.fs.path.join(ctx.allocator, &.{ pkg_a_staging, "usr", "bin" });
    defer ctx.allocator.free(usr_bin_a);
    try path.ensureDirExists(usr_bin_a);
    const tool_a_path = try std.fs.path.join(ctx.allocator, &.{ usr_bin_a, "tool-a" });
    defer ctx.allocator.free(tool_a_path);
    var tool_a = try path.makePathAndOpenFile(tool_a_path);
    try tool_a.writeStreamingAll(path.currentIo(), "#!/bin/sh\necho tool-a\n");
    tool_a.close(path.currentIo());

    // Compute content hash for A
    const content_hash_a = try hash.calculateStoreContentHash(ctx.allocator, pkg_a_staging, null);
    defer ctx.allocator.free(content_hash_a);

    // Create manifest.v1 for A
    const mere_dir_a = try std.fs.path.join(ctx.allocator, &.{ pkg_a_staging, manifest.META_DIR });
    defer ctx.allocator.free(mere_dir_a);
    try path.ensureDirExists(mere_dir_a);

    var content_hash_bytes_a: [32]u8 = undefined;
    _ = std.fmt.hexToBytes(&content_hash_bytes_a, content_hash_a) catch unreachable;
    const pkg_manifest_a = manifest.PackageManifestV1{
        .schema_version = 1,
        .created_at = 1706745600,
        .release = 1,
        .arch = th.host_arch,
        .name = "pkgA",
        .version = "1.0.0",
        .content_hash = content_hash_bytes_a,
    };

    // Use writeManifest to create both manifest.v1 and manifest.v1.sig
    const secret_key_a = try sign.SecretKey.loadFromFile(ctx, key_path);
    try manifest.writeManifest(ctx, pkg_a_staging, &pkg_manifest_a, &secret_key_a.key);
    try writeProjectionForPackageDir(ctx, pkg_a_staging);

    pkg_a.content_hash = try ctx.allocator.dupe(u8, content_hash_a);
    pkg_a_file = try finalizeTestPackageArchive(ctx, &pkg_a, pkg_a_staging, packages_dir);

    // Sign package A
    ctx.signing_key_path = key_path;
    const sig_a = try sign.signWithResolvedKey(ctx, pkg_a_file, null, null);
    const sig_len = sign.signature_len;
    var sig_buf_a = try ctx.allocator.alloc(u8, sig_len);
    std.mem.copyForwards(u8, sig_buf_a, sig_a[0..sig_len]);
    pkg_a.signature = sig_buf_a[0..sig_len];
    _ = try repo.db.insertPackageTransaction(&pkg_a, null);
    pkg_a.deinit();

    // Create package C (will be added when the root is republished)
    var pkg_c = package.Package.init(ctx);
    pkg_c.name = try ctx.allocator.dupe(u8, "pkgC");
    pkg_c.version = try ctx.allocator.dupe(u8, "3.0.0");
    pkg_c.release = 1;
    pkg_c.arch = try ctx.allocator.dupe(u8, th.host_arch);

    var pkg_c_file: []const u8 = "";
    defer if (pkg_c_file.len > 0) ctx.allocator.free(pkg_c_file);

    // Create staging dir for package C
    const pkg_c_staging = try std.fs.path.join(ctx.allocator, &.{ test_env.path, "pkg_c_staging" });
    defer ctx.allocator.free(pkg_c_staging);
    try path.ensureDirExists(pkg_c_staging);

    // Create usr/bin/tool-c
    const usr_bin_c = try std.fs.path.join(ctx.allocator, &.{ pkg_c_staging, "usr", "bin" });
    defer ctx.allocator.free(usr_bin_c);
    try path.ensureDirExists(usr_bin_c);
    const tool_c_path = try std.fs.path.join(ctx.allocator, &.{ usr_bin_c, "tool-c" });
    defer ctx.allocator.free(tool_c_path);
    var tool_c = try path.makePathAndOpenFile(tool_c_path);
    try tool_c.writeStreamingAll(path.currentIo(), "#!/bin/sh\necho tool-c\n");
    tool_c.close(path.currentIo());

    // Compute content hash for C
    const content_hash_c = try hash.calculateStoreContentHash(ctx.allocator, pkg_c_staging, null);
    defer ctx.allocator.free(content_hash_c);

    // Create manifest.v1 for C
    const mere_dir_c = try std.fs.path.join(ctx.allocator, &.{ pkg_c_staging, manifest.META_DIR });
    defer ctx.allocator.free(mere_dir_c);
    try path.ensureDirExists(mere_dir_c);

    var content_hash_bytes_c: [32]u8 = undefined;
    _ = std.fmt.hexToBytes(&content_hash_bytes_c, content_hash_c) catch unreachable;
    const pkg_manifest_c = manifest.PackageManifestV1{
        .schema_version = 1,
        .created_at = 1706745600,
        .release = 1,
        .arch = th.host_arch,
        .name = "pkgC",
        .version = "3.0.0",
        .content_hash = content_hash_bytes_c,
    };

    // Use writeManifest to create both manifest.v1 and manifest.v1.sig
    const secret_key_c = try sign.SecretKey.loadFromFile(ctx, key_path);
    try manifest.writeManifest(ctx, pkg_c_staging, &pkg_manifest_c, &secret_key_c.key);
    try writeProjectionForPackageDir(ctx, pkg_c_staging);

    pkg_c.content_hash = try ctx.allocator.dupe(u8, content_hash_c);
    pkg_c_file = try finalizeTestPackageArchive(ctx, &pkg_c, pkg_c_staging, packages_dir);

    // Sign package C
    const sig_c = try sign.signWithResolvedKey(ctx, pkg_c_file, null, null);
    var sig_buf_c = try ctx.allocator.alloc(u8, sig_len);
    std.mem.copyForwards(u8, sig_buf_c, sig_c[0..sig_len]);
    pkg_c.signature = sig_buf_c[0..sig_len];
    _ = try repo.db.insertPackageTransaction(&pkg_c, null);
    pkg_c.deinit();

    // Sign the database
    const sig_path = try std.fs.path.join(std.testing.allocator, &.{ repo_dir, "repo.db.sig" });
    defer std.testing.allocator.free(sig_path);
    _ = try sign.writeSignatureFileWithResolver(ctx, db_path, sig_path, null, null);

    // Setup config with repo
    const fingerprint = try keypair.public_key.fingerprint(std.testing.allocator);
    defer std.testing.allocator.free(fingerprint);

    const user_keys_dir = try std.fs.path.join(std.testing.allocator, &.{ test_env.path, ".mere", "keys" });
    defer std.testing.allocator.free(user_keys_dir);
    try path.ensureDirExists(user_keys_dir);
    const user_pub = try std.fs.path.join(std.testing.allocator, &.{ user_keys_dir, "repo.pub" });
    defer std.testing.allocator.free(user_pub);
    try keypair.public_key.saveToFile(ctx, user_pub);

    const repo_url = try std.testing.allocator.print("file://{s}", .{repo_dir});
    defer std.testing.allocator.free(repo_url);

    var fps: std.ArrayList([]const u8) = .empty;
    try fps.append(ctx.allocator, try ctx.allocator.dupe(u8, fingerprint));

    try ctx.configuration.?.repos.append(ctx.allocator, config_mod.RepoConfig{
        .name = try ctx.allocator.dupe(u8, "repo"),
        .url = try ctx.allocator.dupe(u8, repo_url),
        .priority = 100,
        .trusted_fingerprints = fps,
    });

    // Create RepoCache and sync
    var repocache = try RepoCache.fromConfig(ctx, &ctx.configuration.?.repos.items[0]);
    defer repocache.deinit();
    var http_client = try download.HttpTransferClient.init(ctx, "mere");
    defer download.HttpTransferClient.cleanupFn(ctx, http_client);
    const client = http_client.client();
    var loaded_keys = try sign.loadAllKeys(ctx);
    defer {
        for (loaded_keys.items) |*key| key.deinit(ctx.allocator);
        loaded_keys.deinit(ctx.allocator);
    }
    try repocache.sync(client, .{}, loaded_keys.items);
    try repocache.ensureRepository(loaded_keys.items);

    var repocaches = [_]*RepoCache{&repocache};

    const profile_name = "lifecycle-test";
    const profile_dir = try std.fs.path.join(ctx.allocator, &.{ test_env.path, "mere", "profiles", profile_name });
    defer ctx.allocator.free(profile_dir);

    const root_dir = try profile.getRootPath(ctx.allocator, profile_dir);
    defer ctx.allocator.free(root_dir);

    // Step 1: Install pkgA → the first generation, current, and the root
    // compatibility link through which the paths below resolve.
    const pkg_a_names = [_][]const u8{"pkgA"};
    try installPackagesToProfile(ctx, &repocaches, pkg_a_names[0..], client, false, false, profile_name, null);

    try std.Io.Dir.accessAbsolute(path.currentIo(), root_dir, .{});
    try std.testing.expectEqual(@as(?u32, 1), try generation.getCurrentGeneration(ctx, profile_dir));

    // Verify tool-a exists in the published generation
    const root_tool_a = try std.fs.path.join(ctx.allocator, &.{ root_dir, "usr", "bin", "tool-a" });
    defer ctx.allocator.free(root_tool_a);
    try expectProfileEntryBacked(ctx, root_tool_a);

    // Verify tool-c does NOT exist before the second publish
    const root_tool_c = try std.fs.path.join(ctx.allocator, &.{ root_dir, "usr", "bin", "tool-c" });
    defer ctx.allocator.free(root_tool_c);
    try expectProfileEntryAbsent(root_tool_c);

    // Step 2: Install pkgC → a second generation
    const pkg_c_names = [_][]const u8{"pkgC"};
    try installPackagesToProfile(ctx, &repocaches, pkg_c_names[0..], client, false, false, profile_name, null);

    // Additive install: both tools are present in the new generation
    try expectProfileEntryBacked(ctx, root_tool_a);
    try expectProfileEntryBacked(ctx, root_tool_c);

    const root_manifest_path = try std.fs.path.join(ctx.allocator, &.{ root_dir, "profile.kdl" });
    defer ctx.allocator.free(root_manifest_path);
    const root_manifest_data = blk: {
        const file = try path.openExistingFile(root_manifest_path);
        defer file.close(path.currentIo());
        const stat = try file.stat(path.currentIo());
        const data = try ctx.allocator.alloc(u8, @intCast(stat.size));
        errdefer ctx.allocator.free(data);
        const len = try file.readPositionalAll(path.currentIo(), data, 0);
        break :blk data[0..len];
    };
    defer ctx.allocator.free(root_manifest_data);
    try std.testing.expect(std.mem.indexOf(u8, root_manifest_data, "pkgA") != null);
    try std.testing.expect(std.mem.indexOf(u8, root_manifest_data, "pkgC") != null);

    // Named profiles keep generations like the system profile: the first
    // is still there to roll back to.
    try std.testing.expectEqual(@as(?u32, 2), try generation.getCurrentGeneration(ctx, profile_dir));
    const test_store_root = try std.fs.path.join(ctx.allocator, &.{ ctx.root_path, "mere", "store" });
    defer ctx.allocator.free(test_store_root);
    const all_gens = try generation.listGenerations(ctx, test_store_root, profile_dir);
    defer ctx.allocator.free(all_gens);
    try std.testing.expectEqualSlices(u32, &.{ 1, 2 }, all_gens);
    const first_tool_c = try std.fs.path.join(ctx.allocator, &.{ profile_dir, "gen-1", "usr", "bin", "tool-c" });
    defer ctx.allocator.free(first_tool_c);
    try expectProfileEntryAbsent(first_tool_c);
}

test "integration: symlink tree conflict detection" {
    // This test verifies that path conflicts are detected when two packages
    // provide the same file path with different targets.
    // Per spec #18: Path conflicts are hard errors with no silent resolution.

    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }
    const ctx = &test_env.ctx;

    ctx.configuration = config_mod.Config.init(ctx, ctx.allocator);
    defer {
        if (ctx.configuration) |*cfg| {
            cfg.deinit();
        }
        ctx.configuration = null;
    }

    // Create repo
    const repo_dir = try std.fs.path.join(std.testing.allocator, &.{ test_env.path, "repo" });
    defer std.testing.allocator.free(repo_dir);
    {
        var d = try path.makePathAndOpenDir(repo_dir);
        d.close(path.currentIo());
    }

    const db_path = try std.fs.path.join(std.testing.allocator, &.{ repo_dir, "repo.db" });
    defer std.testing.allocator.free(db_path);
    var f = try path.makePathAndOpenFile(db_path);
    f.close(path.currentIo());

    const keypair = try sign.generateKeyPair();
    const pub_path = try std.fs.path.join(std.testing.allocator, &.{ repo_dir, "repo.db.pub" });
    defer std.testing.allocator.free(pub_path);
    const key_path = try std.fs.path.join(std.testing.allocator, &.{ repo_dir, "repo.db.key" });
    defer std.testing.allocator.free(key_path);
    try keypair.public_key.saveToFile(ctx, pub_path);
    try keypair.secret_key.saveToFile(ctx, key_path);

    var repo = try Repository.init(ctx, repo_dir, false);
    defer repo.deinit();

    const packages_dir = try std.fs.path.join(std.testing.allocator, &.{ repo_dir, "packages" });
    defer std.testing.allocator.free(packages_dir);
    try path.ensureDirExists(packages_dir);

    // Create package X with /usr/bin/conflict-tool
    var pkg_x = package.Package.init(ctx);
    pkg_x.name = try ctx.allocator.dupe(u8, "pkgX");
    pkg_x.version = try ctx.allocator.dupe(u8, "1.0.0");
    pkg_x.release = 1;
    pkg_x.arch = try ctx.allocator.dupe(u8, th.host_arch);

    var pkg_x_file: []const u8 = "";
    defer if (pkg_x_file.len > 0) ctx.allocator.free(pkg_x_file);

    const pkg_x_staging = try std.fs.path.join(ctx.allocator, &.{ test_env.path, "pkg_x_staging" });
    defer ctx.allocator.free(pkg_x_staging);
    try path.ensureDirExists(pkg_x_staging);

    const usr_bin_x = try std.fs.path.join(ctx.allocator, &.{ pkg_x_staging, "usr", "bin" });
    defer ctx.allocator.free(usr_bin_x);
    try path.ensureDirExists(usr_bin_x);
    const conflict_tool_x = try std.fs.path.join(ctx.allocator, &.{ usr_bin_x, "conflict-tool" });
    defer ctx.allocator.free(conflict_tool_x);
    var tool_x = try path.makePathAndOpenFile(conflict_tool_x);
    try tool_x.writeStreamingAll(path.currentIo(), "#!/bin/sh\necho from X\n");
    tool_x.close(path.currentIo());

    const content_hash_x = try hash.calculateStoreContentHash(ctx.allocator, pkg_x_staging, null);
    defer ctx.allocator.free(content_hash_x);

    const mere_dir_x = try std.fs.path.join(ctx.allocator, &.{ pkg_x_staging, manifest.META_DIR });
    defer ctx.allocator.free(mere_dir_x);
    try path.ensureDirExists(mere_dir_x);

    var content_hash_bytes_x: [32]u8 = undefined;
    _ = std.fmt.hexToBytes(&content_hash_bytes_x, content_hash_x) catch unreachable;
    const pkg_manifest_x = manifest.PackageManifestV1{
        .schema_version = 1,
        .created_at = 1706745600,
        .release = 1,
        .arch = th.host_arch,
        .name = "pkgX",
        .version = "1.0.0",
        .content_hash = content_hash_bytes_x,
    };

    // Use writeManifest to create both manifest.v1 and manifest.v1.sig
    const secret_key_x = try sign.SecretKey.loadFromFile(ctx, key_path);
    try manifest.writeManifest(ctx, pkg_x_staging, &pkg_manifest_x, &secret_key_x.key);
    try writeProjectionForPackageDir(ctx, pkg_x_staging);

    pkg_x.content_hash = try ctx.allocator.dupe(u8, content_hash_x);
    pkg_x_file = try finalizeTestPackageArchive(ctx, &pkg_x, pkg_x_staging, packages_dir);

    ctx.signing_key_path = key_path;
    const sig_x = try sign.signWithResolvedKey(ctx, pkg_x_file, null, null);
    const sig_len = sign.signature_len;
    var sig_buf_x = try ctx.allocator.alloc(u8, sig_len);
    std.mem.copyForwards(u8, sig_buf_x, sig_x[0..sig_len]);
    pkg_x.signature = sig_buf_x[0..sig_len];
    _ = try repo.db.insertPackageTransaction(&pkg_x, null);
    pkg_x.deinit();

    // Create package Y with SAME /usr/bin/conflict-tool (different content)
    var pkg_y = package.Package.init(ctx);
    pkg_y.name = try ctx.allocator.dupe(u8, "pkgY");
    pkg_y.version = try ctx.allocator.dupe(u8, "2.0.0");
    pkg_y.release = 1;
    pkg_y.arch = try ctx.allocator.dupe(u8, th.host_arch);

    var pkg_y_file: []const u8 = "";
    defer if (pkg_y_file.len > 0) ctx.allocator.free(pkg_y_file);

    const pkg_y_staging = try std.fs.path.join(ctx.allocator, &.{ test_env.path, "pkg_y_staging" });
    defer ctx.allocator.free(pkg_y_staging);
    try path.ensureDirExists(pkg_y_staging);

    const usr_bin_y = try std.fs.path.join(ctx.allocator, &.{ pkg_y_staging, "usr", "bin" });
    defer ctx.allocator.free(usr_bin_y);
    try path.ensureDirExists(usr_bin_y);
    const conflict_tool_y = try std.fs.path.join(ctx.allocator, &.{ usr_bin_y, "conflict-tool" });
    defer ctx.allocator.free(conflict_tool_y);
    var tool_y = try path.makePathAndOpenFile(conflict_tool_y);
    try tool_y.writeStreamingAll(path.currentIo(), "#!/bin/sh\necho from Y\n"); // Different content!
    tool_y.close(path.currentIo());

    const content_hash_y = try hash.calculateStoreContentHash(ctx.allocator, pkg_y_staging, null);
    defer ctx.allocator.free(content_hash_y);

    const mere_dir_y = try std.fs.path.join(ctx.allocator, &.{ pkg_y_staging, manifest.META_DIR });
    defer ctx.allocator.free(mere_dir_y);
    try path.ensureDirExists(mere_dir_y);

    var content_hash_bytes_y: [32]u8 = undefined;
    _ = std.fmt.hexToBytes(&content_hash_bytes_y, content_hash_y) catch unreachable;
    const pkg_manifest_y = manifest.PackageManifestV1{
        .schema_version = 1,
        .created_at = 1706745600,
        .release = 1,
        .arch = th.host_arch,
        .name = "pkgY",
        .version = "2.0.0",
        .content_hash = content_hash_bytes_y,
    };

    // Use writeManifest to create both manifest.v1 and manifest.v1.sig
    const secret_key_y = try sign.SecretKey.loadFromFile(ctx, key_path);
    try manifest.writeManifest(ctx, pkg_y_staging, &pkg_manifest_y, &secret_key_y.key);
    try writeProjectionForPackageDir(ctx, pkg_y_staging);

    pkg_y.content_hash = try ctx.allocator.dupe(u8, content_hash_y);
    pkg_y_file = try finalizeTestPackageArchive(ctx, &pkg_y, pkg_y_staging, packages_dir);

    const sig_y = try sign.signWithResolvedKey(ctx, pkg_y_file, null, null);
    var sig_buf_y = try ctx.allocator.alloc(u8, sig_len);
    std.mem.copyForwards(u8, sig_buf_y, sig_y[0..sig_len]);
    pkg_y.signature = sig_buf_y[0..sig_len];
    _ = try repo.db.insertPackageTransaction(&pkg_y, null);
    pkg_y.deinit();

    // Create pkgMain that depends on both pkgX and pkgY - installing it will pull both
    var pkg_main = package.Package.init(ctx);
    pkg_main.name = try ctx.allocator.dupe(u8, "pkgMain");
    pkg_main.version = try ctx.allocator.dupe(u8, "1.0.0");
    pkg_main.release = 1;
    pkg_main.arch = try ctx.allocator.dupe(u8, th.host_arch);

    var pkg_main_file: []const u8 = "";
    defer if (pkg_main_file.len > 0) ctx.allocator.free(pkg_main_file);

    const pkg_main_staging = try std.fs.path.join(ctx.allocator, &.{ test_env.path, "pkg_main_staging" });
    defer ctx.allocator.free(pkg_main_staging);
    try path.ensureDirExists(pkg_main_staging);

    // Create empty content for main package
    const mere_dir_main = try std.fs.path.join(ctx.allocator, &.{ pkg_main_staging, manifest.META_DIR });
    defer ctx.allocator.free(mere_dir_main);
    try path.ensureDirExists(mere_dir_main);

    const content_hash_main = try hash.calculateStoreContentHash(ctx.allocator, pkg_main_staging, null);
    defer ctx.allocator.free(content_hash_main);

    var content_hash_bytes_main: [32]u8 = undefined;
    _ = std.fmt.hexToBytes(&content_hash_bytes_main, content_hash_main) catch unreachable;
    const pkg_manifest_main = manifest.PackageManifestV1{
        .schema_version = 1,
        .created_at = 1706745600,
        .release = 1,
        .arch = th.host_arch,
        .name = "pkgMain",
        .version = "1.0.0",
        .content_hash = content_hash_bytes_main,
    };

    // Use writeManifest to create both manifest.v1 and manifest.v1.sig
    const secret_key_main = try sign.SecretKey.loadFromFile(ctx, key_path);
    try manifest.writeManifest(ctx, pkg_main_staging, &pkg_manifest_main, &secret_key_main.key);
    try writeProjectionForPackageDir(ctx, pkg_main_staging);

    pkg_main.content_hash = try ctx.allocator.dupe(u8, content_hash_main);
    pkg_main_file = try finalizeTestPackageArchive(ctx, &pkg_main, pkg_main_staging, packages_dir);

    const sig_main = try sign.signWithResolvedKey(ctx, pkg_main_file, null, null);
    var sig_buf_main = try ctx.allocator.alloc(u8, sig_len);
    std.mem.copyForwards(u8, sig_buf_main, sig_main[0..sig_len]);
    pkg_main.signature = sig_buf_main[0..sig_len];
    try pkg_main.addDependency("pkgX", package.DependencyType.elf_needed);
    try pkg_main.addDependency("pkgY", package.DependencyType.elf_needed);
    _ = try repo.db.insertPackageTransaction(&pkg_main, null);
    pkg_main.deinit();

    // Sign the database
    const sig_path = try std.fs.path.join(std.testing.allocator, &.{ repo_dir, "repo.db.sig" });
    defer std.testing.allocator.free(sig_path);
    _ = try sign.writeSignatureFileWithResolver(ctx, db_path, sig_path, null, null);

    // Setup config
    const fingerprint = try keypair.public_key.fingerprint(std.testing.allocator);
    defer std.testing.allocator.free(fingerprint);

    const user_keys_dir = try std.fs.path.join(std.testing.allocator, &.{ test_env.path, ".mere", "keys" });
    defer std.testing.allocator.free(user_keys_dir);
    try path.ensureDirExists(user_keys_dir);
    const user_pub = try std.fs.path.join(std.testing.allocator, &.{ user_keys_dir, "repo.pub" });
    defer std.testing.allocator.free(user_pub);
    try keypair.public_key.saveToFile(ctx, user_pub);

    const repo_url = try std.testing.allocator.print("file://{s}", .{repo_dir});
    defer std.testing.allocator.free(repo_url);

    var fps: std.ArrayList([]const u8) = .empty;
    try fps.append(ctx.allocator, try ctx.allocator.dupe(u8, fingerprint));

    try ctx.configuration.?.repos.append(ctx.allocator, config_mod.RepoConfig{
        .name = try ctx.allocator.dupe(u8, "repo"),
        .url = try ctx.allocator.dupe(u8, repo_url),
        .priority = 100,
        .trusted_fingerprints = fps,
    });

    var repocache = try RepoCache.fromConfig(ctx, &ctx.configuration.?.repos.items[0]);
    defer repocache.deinit();
    var http_client = try download.HttpTransferClient.init(ctx, "mere");
    defer download.HttpTransferClient.cleanupFn(ctx, http_client);
    const client = http_client.client();
    var loaded_keys = try sign.loadAllKeys(ctx);
    defer {
        for (loaded_keys.items) |*key| key.deinit(ctx.allocator);
        loaded_keys.deinit(ctx.allocator);
    }
    try repocache.sync(client, .{}, loaded_keys.items);
    try repocache.ensureRepository(loaded_keys.items);

    var repocaches = [_]*RepoCache{&repocache};

    // Try to install pkgMain (which depends on both pkgX and pkgY)
    // This should fail with ConflictingProvision because both packages
    // provide /usr/bin/conflict-tool with different content
    const single = [_][]const u8{"pkgMain"};
    const result = installPackagesToProfile(ctx, &repocaches, single[0..], client, false, false, "conflict-test", null);
    try std.testing.expectError(error.ConflictingProvision, result);
}

test "integration: multi-repository priority selection" {
    // Test that when the same package exists in multiple repos,
    // the one from the higher-priority repo (lower priority number) is selected.
    // Setup:
    // - Repo "high" (priority 10): contains "sharedPkg" version 2.0.0 with unique content
    // - Repo "low" (priority 100): contains "sharedPkg" version 1.0.0 with different content
    // Expected: Installing "sharedPkg" installs version 2.0.0 from "high" repo

    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }
    const ctx = &test_env.ctx;

    ctx.configuration = config_mod.Config.init(ctx, ctx.allocator);
    defer {
        if (ctx.configuration) |*cfg| {
            cfg.deinit();
        }
        ctx.configuration = null;
    }

    // Create directories for both repos
    const high_repo_dir = try std.fs.path.join(std.testing.allocator, &.{ test_env.path, "high_repo" });
    defer std.testing.allocator.free(high_repo_dir);
    const low_repo_dir = try std.fs.path.join(std.testing.allocator, &.{ test_env.path, "low_repo" });
    defer std.testing.allocator.free(low_repo_dir);

    {
        var d1 = try path.makePathAndOpenDir(high_repo_dir);
        d1.close(path.currentIo());
        var d2 = try path.makePathAndOpenDir(low_repo_dir);
        d2.close(path.currentIo());
    }

    // Create DB files. Repository.init always uses the fixed repo.db/
    // repo.db.sig filenames regardless of the containing directory's name.
    const db_path_high = try std.fs.path.join(std.testing.allocator, &.{ high_repo_dir, "repo.db" });
    defer std.testing.allocator.free(db_path_high);
    const db_path_low = try std.fs.path.join(std.testing.allocator, &.{ low_repo_dir, "repo.db" });
    defer std.testing.allocator.free(db_path_low);
    {
        var f1 = try path.makePathAndOpenFile(db_path_high);
        f1.close(path.currentIo());
        var f2 = try path.makePathAndOpenFile(db_path_low);
        f2.close(path.currentIo());
    }

    // Generate keypairs
    const keypair_high = try sign.generateKeyPair();
    const key_path_high = try std.fs.path.join(std.testing.allocator, &.{ high_repo_dir, "high_repo.key" });
    defer std.testing.allocator.free(key_path_high);
    try keypair_high.secret_key.saveToFile(ctx, key_path_high);

    const keypair_low = try sign.generateKeyPair();
    const key_path_low = try std.fs.path.join(std.testing.allocator, &.{ low_repo_dir, "low_repo.key" });
    defer std.testing.allocator.free(key_path_low);
    try keypair_low.secret_key.saveToFile(ctx, key_path_low);

    // Initialize repositories
    var repo_high = try Repository.init(ctx, high_repo_dir, false);
    defer repo_high.deinit();
    var repo_low = try Repository.init(ctx, low_repo_dir, false);
    defer repo_low.deinit();

    const sig_len = sign.signature_len;

    // Create packages directories
    const packages_dir_high = try std.fs.path.join(std.testing.allocator, &.{ high_repo_dir, "packages" });
    defer std.testing.allocator.free(packages_dir_high);
    try path.ensureDirExists(packages_dir_high);

    const packages_dir_low = try std.fs.path.join(std.testing.allocator, &.{ low_repo_dir, "packages" });
    defer std.testing.allocator.free(packages_dir_low);
    try path.ensureDirExists(packages_dir_low);

    // Create sharedPkg 2.0.0 in high-priority repo
    var pkg_high = package.Package.init(ctx);
    pkg_high.name = try ctx.allocator.dupe(u8, "sharedPkg");
    pkg_high.version = try ctx.allocator.dupe(u8, "2.0.0");
    pkg_high.release = 1;
    pkg_high.arch = try ctx.allocator.dupe(u8, th.host_arch);

    var pkg_high_file: []const u8 = "";
    defer if (pkg_high_file.len > 0) ctx.allocator.free(pkg_high_file);

    const pkg_high_staging = try std.fs.path.join(ctx.allocator, &.{ test_env.path, "pkg_high_staging" });
    defer ctx.allocator.free(pkg_high_staging);
    try path.ensureDirExists(pkg_high_staging);

    // Create unique content for high-priority version
    const usr_bin_high = try std.fs.path.join(ctx.allocator, &.{ pkg_high_staging, "usr", "bin" });
    defer ctx.allocator.free(usr_bin_high);
    try path.ensureDirExists(usr_bin_high);
    const tool_high = try std.fs.path.join(ctx.allocator, &.{ usr_bin_high, "shared-tool" });
    defer ctx.allocator.free(tool_high);
    var tool_high_f = try path.makePathAndOpenFile(tool_high);
    try tool_high_f.writeStreamingAll(path.currentIo(), "#!/bin/sh\necho version 2.0.0 from high priority\n");
    tool_high_f.close(path.currentIo());

    const content_hash_high = try hash.calculateStoreContentHash(ctx.allocator, pkg_high_staging, null);
    defer ctx.allocator.free(content_hash_high);

    const mere_dir_high = try std.fs.path.join(ctx.allocator, &.{ pkg_high_staging, manifest.META_DIR });
    defer ctx.allocator.free(mere_dir_high);
    try path.ensureDirExists(mere_dir_high);

    var content_hash_bytes_high: [32]u8 = undefined;
    _ = std.fmt.hexToBytes(&content_hash_bytes_high, content_hash_high) catch unreachable;
    const pkg_manifest_high = manifest.PackageManifestV1{
        .schema_version = 1,
        .created_at = 1706745600,
        .release = 1,
        .arch = th.host_arch,
        .name = "sharedPkg",
        .version = "2.0.0",
        .content_hash = content_hash_bytes_high,
    };

    // Use writeManifest to create both manifest.v1 and manifest.v1.sig
    const secret_key_high = try sign.SecretKey.loadFromFile(ctx, key_path_high);
    try manifest.writeManifest(ctx, pkg_high_staging, &pkg_manifest_high, &secret_key_high.key);
    try writeProjectionForPackageDir(ctx, pkg_high_staging);

    pkg_high.content_hash = try ctx.allocator.dupe(u8, content_hash_high);
    pkg_high_file = try finalizeTestPackageArchive(ctx, &pkg_high, pkg_high_staging, packages_dir_high);

    ctx.signing_key_path = key_path_high;
    const sig_high = try sign.signWithResolvedKey(ctx, pkg_high_file, null, null);
    var sig_buf_high = try ctx.allocator.alloc(u8, sig_len);
    std.mem.copyForwards(u8, sig_buf_high, sig_high[0..sig_len]);
    pkg_high.signature = sig_buf_high[0..sig_len];
    _ = try repo_high.db.insertPackageTransaction(&pkg_high, null);
    pkg_high.deinit();

    // Create sharedPkg 1.0.0 in low-priority repo (different content)
    var pkg_low = package.Package.init(ctx);
    pkg_low.name = try ctx.allocator.dupe(u8, "sharedPkg");
    pkg_low.version = try ctx.allocator.dupe(u8, "1.0.0");
    pkg_low.release = 1;
    pkg_low.arch = try ctx.allocator.dupe(u8, th.host_arch);

    var pkg_low_file: []const u8 = "";
    defer if (pkg_low_file.len > 0) ctx.allocator.free(pkg_low_file);

    const pkg_low_staging = try std.fs.path.join(ctx.allocator, &.{ test_env.path, "pkg_low_staging" });
    defer ctx.allocator.free(pkg_low_staging);
    try path.ensureDirExists(pkg_low_staging);

    // Create unique content for low-priority version
    const usr_bin_low = try std.fs.path.join(ctx.allocator, &.{ pkg_low_staging, "usr", "bin" });
    defer ctx.allocator.free(usr_bin_low);
    try path.ensureDirExists(usr_bin_low);
    const tool_low = try std.fs.path.join(ctx.allocator, &.{ usr_bin_low, "shared-tool" });
    defer ctx.allocator.free(tool_low);
    var tool_low_f = try path.makePathAndOpenFile(tool_low);
    try tool_low_f.writeStreamingAll(path.currentIo(), "#!/bin/sh\necho version 1.0.0 from low priority\n");
    tool_low_f.close(path.currentIo());

    const content_hash_low = try hash.calculateStoreContentHash(ctx.allocator, pkg_low_staging, null);
    defer ctx.allocator.free(content_hash_low);

    const mere_dir_low = try std.fs.path.join(ctx.allocator, &.{ pkg_low_staging, manifest.META_DIR });
    defer ctx.allocator.free(mere_dir_low);
    try path.ensureDirExists(mere_dir_low);

    var content_hash_bytes_low: [32]u8 = undefined;
    _ = std.fmt.hexToBytes(&content_hash_bytes_low, content_hash_low) catch unreachable;
    const pkg_manifest_low = manifest.PackageManifestV1{
        .schema_version = 1,
        .created_at = 1706745600,
        .release = 1,
        .arch = th.host_arch,
        .name = "sharedPkg",
        .version = "1.0.0",
        .content_hash = content_hash_bytes_low,
    };

    // Use writeManifest to create both manifest.v1 and manifest.v1.sig
    const secret_key_low = try sign.SecretKey.loadFromFile(ctx, key_path_low);
    try manifest.writeManifest(ctx, pkg_low_staging, &pkg_manifest_low, &secret_key_low.key);
    try writeProjectionForPackageDir(ctx, pkg_low_staging);

    pkg_low.content_hash = try ctx.allocator.dupe(u8, content_hash_low);
    pkg_low_file = try finalizeTestPackageArchive(ctx, &pkg_low, pkg_low_staging, packages_dir_low);

    ctx.signing_key_path = key_path_low;
    const sig_low = try sign.signWithResolvedKey(ctx, pkg_low_file, null, null);
    var sig_buf_low = try ctx.allocator.alloc(u8, sig_len);
    std.mem.copyForwards(u8, sig_buf_low, sig_low[0..sig_len]);
    pkg_low.signature = sig_buf_low[0..sig_len];
    _ = try repo_low.db.insertPackageTransaction(&pkg_low, null);
    pkg_low.deinit();

    // Sign database files
    const sig_path_high = try std.fs.path.join(std.testing.allocator, &.{ high_repo_dir, "repo.db.sig" });
    defer std.testing.allocator.free(sig_path_high);
    ctx.signing_key_path = key_path_high;
    _ = try sign.writeSignatureFileWithResolver(ctx, db_path_high, sig_path_high, null, null);

    const sig_path_low = try std.fs.path.join(std.testing.allocator, &.{ low_repo_dir, "repo.db.sig" });
    defer std.testing.allocator.free(sig_path_low);
    ctx.signing_key_path = key_path_low;
    _ = try sign.writeSignatureFileWithResolver(ctx, db_path_low, sig_path_low, null, null);

    // Setup fingerprints
    const fingerprint_high = try keypair_high.public_key.fingerprint(std.testing.allocator);
    defer std.testing.allocator.free(fingerprint_high);
    const fingerprint_low = try keypair_low.public_key.fingerprint(std.testing.allocator);
    defer std.testing.allocator.free(fingerprint_low);

    // Copy public keys to user keys directory
    const user_keys_dir = try std.fs.path.join(std.testing.allocator, &.{ test_env.path, ".mere", "keys" });
    defer std.testing.allocator.free(user_keys_dir);
    try path.ensureDirExists(user_keys_dir);

    const user_pub_high = try std.fs.path.join(std.testing.allocator, &.{ user_keys_dir, "high_repo.pub" });
    defer std.testing.allocator.free(user_pub_high);
    try keypair_high.public_key.saveToFile(ctx, user_pub_high);

    const user_pub_low = try std.fs.path.join(std.testing.allocator, &.{ user_keys_dir, "low_repo.pub" });
    defer std.testing.allocator.free(user_pub_low);
    try keypair_low.public_key.saveToFile(ctx, user_pub_low);

    // Configure repos (high priority = lower number)
    const repo_url_high = try std.testing.allocator.print("file://{s}", .{high_repo_dir});
    defer std.testing.allocator.free(repo_url_high);
    const repo_url_low = try std.testing.allocator.print("file://{s}", .{low_repo_dir});
    defer std.testing.allocator.free(repo_url_low);

    var fps_high: std.ArrayList([]const u8) = .empty;
    try fps_high.append(ctx.allocator, try ctx.allocator.dupe(u8, fingerprint_high));

    var fps_low: std.ArrayList([]const u8) = .empty;
    try fps_low.append(ctx.allocator, try ctx.allocator.dupe(u8, fingerprint_low));

    // Add high priority repo first (priority 10)
    try ctx.configuration.?.repos.append(ctx.allocator, config_mod.RepoConfig{
        .name = try ctx.allocator.dupe(u8, "high_repo"),
        .url = try ctx.allocator.dupe(u8, repo_url_high),
        .priority = 10,
        .trusted_fingerprints = fps_high,
    });

    // Add low priority repo (priority 100)
    try ctx.configuration.?.repos.append(ctx.allocator, config_mod.RepoConfig{
        .name = try ctx.allocator.dupe(u8, "low_repo"),
        .url = try ctx.allocator.dupe(u8, repo_url_low),
        .priority = 100,
        .trusted_fingerprints = fps_low,
    });

    // Create RepoCaches - pass them in priority order (high first)
    var repocache_high = try RepoCache.fromConfig(ctx, &ctx.configuration.?.repos.items[0]);
    defer repocache_high.deinit();
    var repocache_low = try RepoCache.fromConfig(ctx, &ctx.configuration.?.repos.items[1]);
    defer repocache_low.deinit();

    var http_client = try download.HttpTransferClient.init(ctx, "mere");
    defer download.HttpTransferClient.cleanupFn(ctx, http_client);
    const client = http_client.client();

    var loaded_keys = try sign.loadAllKeys(ctx);
    defer {
        for (loaded_keys.items) |*key| key.deinit(ctx.allocator);
        loaded_keys.deinit(ctx.allocator);
    }

    try repocache_high.sync(client, .{}, loaded_keys.items);
    try repocache_high.ensureRepository(loaded_keys.items);
    try repocache_low.sync(client, .{}, loaded_keys.items);
    try repocache_low.ensureRepository(loaded_keys.items);

    // Pass repocaches in priority order (high priority first)
    var repocaches = [_]*RepoCache{ &repocache_high, &repocache_low };

    // Install sharedPkg - should get version 2.0.0 from high-priority repo
    const profile_name = "priority-test";
    const single = [_][]const u8{"sharedPkg"};
    try installPackagesToProfile(ctx, &repocaches, single[0..], client, false, false, profile_name, null);

    // Verify the installed version is 2.0.0 by checking the store path contains the high-priority content hash
    const profile_dir = try std.fs.path.join(ctx.allocator, &.{ ctx.root_path, "mere", "profiles", profile_name });
    defer ctx.allocator.free(profile_dir);
    const root_dir = try profile.getRootPath(ctx.allocator, profile_dir);
    defer ctx.allocator.free(root_dir);
    const root_manifest_path = try std.fs.path.join(ctx.allocator, &.{ root_dir, "profile.kdl" });
    defer ctx.allocator.free(root_manifest_path);

    const root_manifest_data = blk: {
        const file = try path.openExistingFile(root_manifest_path);
        defer file.close(path.currentIo());
        const stat = try file.stat(path.currentIo());
        const data = try ctx.allocator.alloc(u8, @intCast(stat.size));
        errdefer ctx.allocator.free(data);
        const len = try file.readPositionalAll(path.currentIo(), data, 0);
        break :blk data[0..len];
    };
    defer ctx.allocator.free(root_manifest_data);

    // Verify version 2.0.0 is in the manifest (from high-priority repo)
    try std.testing.expect(std.mem.indexOf(u8, root_manifest_data, "2.0.0") != null);
    // Verify version 1.0.0 is NOT in the manifest
    try std.testing.expect(std.mem.indexOf(u8, root_manifest_data, "1.0.0") == null);
}

test "integration: garbage collection removes unreferenced store paths" {
    // Test the full GC workflow:
    // Note: Each install creates a generation with ONLY the newly installed packages.
    // Generations do NOT carry forward packages from previous generations.
    //
    // 1. Install pkgA (creates gen-1 with only pkgA)
    // 2. Install pkgB (creates gen-2 with only pkgB)
    // 3. Delete gen-1 (A is now unreferenced)
    // 4. Run GC - pkgA should be deleted
    // 5. Verify A is gone, B still exists

    const th = @import("test_helpers.zig");
    const gc = @import("gc.zig");

    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }
    const ctx = &test_env.ctx;

    ctx.configuration = config_mod.Config.init(ctx, ctx.allocator);
    defer {
        if (ctx.configuration) |*cfg| {
            cfg.deinit();
        }
        ctx.configuration = null;
    }

    // Setup repository
    const repo_dir = try std.fs.path.join(std.testing.allocator, &.{ test_env.path, "repo" });
    defer std.testing.allocator.free(repo_dir);
    {
        var d = try path.makePathAndOpenDir(repo_dir);
        d.close(path.currentIo());
    }

    const db_path = try std.fs.path.join(std.testing.allocator, &.{ repo_dir, "repo.db" });
    defer std.testing.allocator.free(db_path);
    {
        var f = try path.makePathAndOpenFile(db_path);
        f.close(path.currentIo());
    }

    const keypair = try sign.generateKeyPair();
    const key_path = try std.fs.path.join(std.testing.allocator, &.{ repo_dir, "repo.key" });
    defer std.testing.allocator.free(key_path);
    try keypair.secret_key.saveToFile(ctx, key_path);

    var repo = try Repository.init(ctx, repo_dir, false);
    defer repo.deinit();

    const sig_len = sign.signature_len;
    const packages_dir = try std.fs.path.join(std.testing.allocator, &.{ repo_dir, "packages" });
    defer std.testing.allocator.free(packages_dir);
    try path.ensureDirExists(packages_dir);

    // Helper to create a package
    const createPackage = struct {
        fn create(
            context: *Context,
            repository: *Repository,
            pkg_name: []const u8,
            pkg_version: []const u8,
            pkgs_dir: []const u8,
            env_path: []const u8,
            signing_key_path: []const u8,
            signature_len: usize,
        ) ![]const u8 {
            var pkg = package.Package.init(context);
            pkg.name = try context.allocator.dupe(u8, pkg_name);
            pkg.version = try context.allocator.dupe(u8, pkg_version);
            pkg.release = 1;
            pkg.arch = try context.allocator.dupe(u8, th.host_arch);
            var pkg_file: []const u8 = "";
            defer if (pkg_file.len > 0) context.allocator.free(pkg_file);

            const staging_name = try context.allocator.print("{s}_staging", .{pkg_name});
            defer context.allocator.free(staging_name);
            const pkg_staging = try std.fs.path.join(context.allocator, &.{ env_path, staging_name });
            defer context.allocator.free(pkg_staging);
            try path.ensureDirExists(pkg_staging);

            // Create unique content
            const usr_bin = try std.fs.path.join(context.allocator, &.{ pkg_staging, "usr", "bin" });
            defer context.allocator.free(usr_bin);
            try path.ensureDirExists(usr_bin);
            const tool_name = try context.allocator.print("{s}-tool", .{pkg_name});
            defer context.allocator.free(tool_name);
            const tool_path = try std.fs.path.join(context.allocator, &.{ usr_bin, tool_name });
            defer context.allocator.free(tool_path);
            var tool_f = try path.makePathAndOpenFile(tool_path);
            const content = try context.allocator.print("#!/bin/sh\necho {s} {s}\n", .{ pkg_name, pkg_version });
            defer context.allocator.free(content);
            try tool_f.writeStreamingAll(path.currentIo(), content);
            tool_f.close(path.currentIo());

            const content_hash_str = try hash.calculateStoreContentHash(context.allocator, pkg_staging, null);
            defer context.allocator.free(content_hash_str);

            const mere_dir = try std.fs.path.join(context.allocator, &.{ pkg_staging, manifest.META_DIR });
            defer context.allocator.free(mere_dir);
            try path.ensureDirExists(mere_dir);

            var content_hash_bytes: [32]u8 = undefined;
            _ = std.fmt.hexToBytes(&content_hash_bytes, content_hash_str) catch unreachable;
            const pkg_manifest = manifest.PackageManifestV1{
                .schema_version = 1,
                .created_at = 1706745600,
                .release = 1,
                .arch = th.host_arch,
                .name = pkg_name,
                .version = pkg_version,
                .content_hash = content_hash_bytes,
            };

            // Use writeManifest to create both manifest.v1 and manifest.v1.sig
            const secret_key = try sign.SecretKey.loadFromFile(context, signing_key_path);
            try manifest.writeManifest(context, pkg_staging, &pkg_manifest, &secret_key.key);
            try writeProjectionForPackageDir(context, pkg_staging);

            pkg.content_hash = try context.allocator.dupe(u8, content_hash_str);
            pkg_file = try finalizeTestPackageArchive(context, &pkg, pkg_staging, pkgs_dir);

            context.signing_key_path = signing_key_path;
            const sig_bytes = try sign.signWithResolvedKey(context, pkg_file, null, null);
            var sig_buf = try context.allocator.alloc(u8, signature_len);
            std.mem.copyForwards(u8, sig_buf, sig_bytes[0..signature_len]);
            pkg.signature = sig_buf[0..signature_len];

            _ = try repository.db.insertPackageTransaction(&pkg, null);

            // Return the content hash (for verification later)
            const result = try context.allocator.dupe(u8, content_hash_str);
            pkg.deinit();
            return result;
        }
    }.create;

    // Create packages
    const hash_a = try createPackage(ctx, &repo, "pkgA", "1.0.0", packages_dir, test_env.path, key_path, sig_len);
    defer ctx.allocator.free(hash_a);
    const hash_b = try createPackage(ctx, &repo, "pkgB", "1.0.0", packages_dir, test_env.path, key_path, sig_len);
    defer ctx.allocator.free(hash_b);

    // Sign DB
    const sig_path = try std.fs.path.join(std.testing.allocator, &.{ repo_dir, "repo.db.sig" });
    defer std.testing.allocator.free(sig_path);
    ctx.signing_key_path = key_path;
    _ = try sign.writeSignatureFileWithResolver(ctx, db_path, sig_path, null, null);

    // Setup config
    const fingerprint = try keypair.public_key.fingerprint(std.testing.allocator);
    defer std.testing.allocator.free(fingerprint);

    const user_keys_dir = try std.fs.path.join(std.testing.allocator, &.{ test_env.path, ".mere", "keys" });
    defer std.testing.allocator.free(user_keys_dir);
    try path.ensureDirExists(user_keys_dir);
    const user_pub = try std.fs.path.join(std.testing.allocator, &.{ user_keys_dir, "repo.pub" });
    defer std.testing.allocator.free(user_pub);
    try keypair.public_key.saveToFile(ctx, user_pub);

    const repo_url = try std.testing.allocator.print("file://{s}", .{repo_dir});
    defer std.testing.allocator.free(repo_url);

    var fps: std.ArrayList([]const u8) = .empty;
    try fps.append(ctx.allocator, try ctx.allocator.dupe(u8, fingerprint));

    try ctx.configuration.?.repos.append(ctx.allocator, config_mod.RepoConfig{
        .name = try ctx.allocator.dupe(u8, "repo"),
        .url = try ctx.allocator.dupe(u8, repo_url),
        .priority = 100,
        .trusted_fingerprints = fps,
    });

    var repocache = try RepoCache.fromConfig(ctx, &ctx.configuration.?.repos.items[0]);
    defer repocache.deinit();
    var http_client = try download.HttpTransferClient.init(ctx, "mere");
    defer download.HttpTransferClient.cleanupFn(ctx, http_client);
    const client = http_client.client();
    var loaded_keys = try sign.loadAllKeys(ctx);
    defer {
        for (loaded_keys.items) |*key| key.deinit(ctx.allocator);
        loaded_keys.deinit(ctx.allocator);
    }
    try repocache.sync(client, .{}, loaded_keys.items);
    try repocache.ensureRepository(loaded_keys.items);

    var repocaches = [_]*RepoCache{&repocache};

    const profile_name = "gc-test";
    const store_dir = try std.fs.path.join(ctx.allocator, &.{ ctx.root_path, "mere", "store" });
    defer ctx.allocator.free(store_dir);
    const gc_roots_dir = try std.fs.path.join(ctx.allocator, &.{ ctx.root_path, "mere", "gc-roots" });
    defer ctx.allocator.free(gc_roots_dir);
    const profiles_dir = try std.fs.path.join(ctx.allocator, &.{ ctx.root_path, "mere", "profiles" });
    defer ctx.allocator.free(profiles_dir);
    const profile_dir = try std.fs.path.join(ctx.allocator, &.{ ctx.root_path, "mere", "profiles", profile_name });
    defer ctx.allocator.free(profile_dir);

    // Step 1: Install pkgA (creates gen-1 with only A)
    const pkg_a_names = [_][]const u8{"pkgA"};
    try installPackagesToProfile(ctx, &repocaches, pkg_a_names[0..], client, false, false, profile_name, null);
    try gcroots.updateRoots(ctx, store_dir, gc_roots_dir, profile_dir, 2);

    const store_path_a = try ctx.allocator.print("{s}/{s}-pkgA-1.0.0", .{ store_dir, hash_a });
    defer ctx.allocator.free(store_path_a);

    // Verify A exists in store
    try std.Io.Dir.accessAbsolute(path.currentIo(), store_path_a, .{});

    // Step 2: Install pkgB (additive: creates gen-2 with A + B)
    const pkg_b_names = [_][]const u8{"pkgB"};
    try installPackagesToProfile(ctx, &repocaches, pkg_b_names[0..], client, false, false, profile_name, null);
    try gcroots.updateRoots(ctx, store_dir, gc_roots_dir, profile_dir, 2);

    const store_path_b = try ctx.allocator.print("{s}/{s}-pkgB-1.0.0", .{ store_dir, hash_b });
    defer ctx.allocator.free(store_path_b);

    // Verify B exists
    try std.Io.Dir.accessAbsolute(path.currentIo(), store_path_b, .{});

    // Both generations exist, both store paths should be rooted
    {
        var gc_result = try gc.collectGarbage(ctx, .{ .dry_run = true });
        defer gc_result.deinit();
        for (gc_result.deleted_paths.items) |deleted_path| {
            try std.testing.expect(!std.mem.startsWith(u8, deleted_path, store_dir));
        }
    }

    // Step 3: Delete gen-1 (A remains referenced by additive gen-2)
    try gcroots.deleteGeneration(ctx, gc_roots_dir, profile_dir, 1);

    // Step 4: Run GC (dry run) - nothing should be collected
    {
        var gc_result = try gc.collectGarbage(ctx, .{ .dry_run = true });
        defer gc_result.deinit();
        for (gc_result.deleted_paths.items) |deleted_path| {
            try std.testing.expect(!std.mem.startsWith(u8, deleted_path, store_dir));
        }
    }

    // Step 5: Run GC for real
    {
        var gc_result = try gc.collectGarbage(ctx, .{ .dry_run = false });
        defer gc_result.deinit();
        for (gc_result.deleted_paths.items) |deleted_path| {
            try std.testing.expect(!std.mem.startsWith(u8, deleted_path, store_dir));
        }
    }

    // Verify both A and B remain reachable
    try std.Io.Dir.accessAbsolute(path.currentIo(), store_path_a, .{});
    try std.Io.Dir.accessAbsolute(path.currentIo(), store_path_b, .{});
}

test "installPackageToProfile symlinks to target profile" {
    // Simplified test that verifies symlinkPackagesToProfile works correctly
    // by creating mock installed packages and verifying symlinks are created.

    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }
    const ctx = &test_env.ctx;

    // Create a mock store directory with a package
    const store_root = try std.fs.path.join(ctx.allocator, &.{ test_env.path, "mere", "store" });
    defer ctx.allocator.free(store_root);

    const content_hash = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    const pkg_store_path = try std.fs.path.join(ctx.allocator, &.{ store_root, content_hash ++ "-test-pkg-1.0.0" });
    defer ctx.allocator.free(pkg_store_path);

    // Create package content in store
    const usr_bin = try std.fs.path.join(ctx.allocator, &.{ pkg_store_path, "usr", "bin" });
    defer ctx.allocator.free(usr_bin);
    try path.ensureDirExists(usr_bin);

    const tool_path = try std.fs.path.join(ctx.allocator, &.{ usr_bin, "test-tool" });
    defer ctx.allocator.free(tool_path);
    var tool_f = try path.makePathAndOpenFile(tool_path);
    try tool_f.writeStreamingAll(path.currentIo(), "#!/bin/sh\necho test\n");
    tool_f.close(path.currentIo());

    try writeProjectionForPackageDir(ctx, pkg_store_path);

    // Create a target profile directory
    const target_profile = try std.fs.path.join(ctx.allocator, &.{ test_env.path, "build-profile" });
    defer ctx.allocator.free(target_profile);
    try path.ensureDirExists(target_profile);

    // Create standard subdirectories
    const subdirs = [_][]const u8{ "bin", "sbin", "lib", "usr", "usr/bin", "usr/lib", "usr/share" };
    for (subdirs) |subdir| {
        const subdir_path = try std.fs.path.join(ctx.allocator, &.{ target_profile, subdir });
        defer ctx.allocator.free(subdir_path);
        try path.ensureDirExists(subdir_path);
    }

    // Create mock installed package info
    var installed_packages = [_]generation.PackageEntry{
        .{
            .name = "test-pkg",
            .version = "1.0.0",
            .release = 1,
            .arch = th.host_arch,
            .store_path = pkg_store_path,
            .content_hash = content_hash,
        },
    };

    // Call symlinkPackagesToProfile directly
    try symlinkPackagesToProfile(ctx, target_profile, &installed_packages, .install);

    // Verify symlink exists in the profile
    const profile_tool = try std.fs.path.join(ctx.allocator, &.{ target_profile, "usr", "bin", "test-tool" });
    defer ctx.allocator.free(profile_tool);

    // Check that the symlink exists
    var link_buf: [std.fs.max_path_bytes]u8 = undefined;
    const link_len = std.Io.Dir.readLinkAbsolute(path.currentIo(), profile_tool, &link_buf) catch |err| {
        std.debug.print("failed to read symlink at {s}: {}\n", .{ profile_tool, err });
        return ctx.fail(err, profile_tool, "failed to read symlink");
    };
    const link_target = link_buf[0..link_len];

    // Verify the symlink points to the store via its logical path
    // (/mere/store/...), not the physical --root staging path. See
    // store.toLogicalStorePath.
    const expected_prefix = try store.toLogicalStorePath(ctx.allocator, ctx.root_path, store_root);
    defer ctx.allocator.free(expected_prefix);
    try std.testing.expectEqualStrings("/mere/store", expected_prefix);
    try std.testing.expect(std.mem.startsWith(u8, link_target, expected_prefix));
    try std.testing.expect(std.mem.indexOf(u8, link_target, "test-tool") != null);
}

// Spec #4.1: Store admission uses atomic rename from staging to final path
test "store admission uses atomic rename from staging directory to final store path" {
    // This test verifies the core store admission invariant (spec #4.1):
    // A package staged in /mere/store/.incoming/<rand>/ is admitted to its
    // final content-addressed path via a single atomic rename(2) syscall.
    // After rename, the staging directory no longer exists and the final
    // path contains the original content.

    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }
    const ctx = &test_env.ctx;

    // Set up store directory structure matching the spec layout
    const store_root = try std.fs.path.join(ctx.allocator, &.{ test_env.path, "mere", "store" });
    defer ctx.allocator.free(store_root);
    const incoming_dir = try std.fs.path.join(ctx.allocator, &.{ store_root, ".incoming" });
    defer ctx.allocator.free(incoming_dir);
    try path.ensureDirExists(incoming_dir);

    // Create staging directory under .incoming/ (same filesystem for atomic rename)
    const staging_dir = try std.fs.path.join(ctx.allocator, &.{ incoming_dir, "test-rand-staging" });
    defer ctx.allocator.free(staging_dir);
    try path.ensureDirExists(staging_dir);

    // Populate staging directory with package content
    const staging_file = try std.fs.path.join(ctx.allocator, &.{ staging_dir, "usr", "bin", "hello" });
    defer ctx.allocator.free(staging_file);
    {
        const parent = std.fs.path.dirname(staging_file).?;
        try path.ensureDirExists(parent);
        var f = try std.Io.Dir.createFileAbsolute(path.currentIo(), staging_file, .{});
        try f.writeStreamingAll(path.currentIo(), "#!/bin/sh\necho hello\n");
        f.close(path.currentIo());
    }

    // Create .mere/manifest.v1 marker in staging (excluded from hash but present in store)
    const mere_dir = try std.fs.path.join(ctx.allocator, &.{ staging_dir, ".mere" });
    defer ctx.allocator.free(mere_dir);
    try path.ensureDirExists(mere_dir);
    const manifest_file = try std.fs.path.join(ctx.allocator, &.{ mere_dir, "manifest.v1" });
    defer ctx.allocator.free(manifest_file);
    {
        var f = try std.Io.Dir.createFileAbsolute(path.currentIo(), manifest_file, .{});
        try f.writeStreamingAll(path.currentIo(), "MEREMFST");
        f.close(path.currentIo());
    }

    // Define the final content-addressed store path
    const content_hash = repeat("b", 64);
    const final_store_path = try std.fs.path.join(ctx.allocator, &.{ store_root, content_hash ++ "-hello-1.0.0" });
    defer ctx.allocator.free(final_store_path);

    // Verify preconditions: staging exists, final does not
    try std.testing.expect(store.storePathExists(staging_dir));
    try std.testing.expect(!store.storePathExists(final_store_path));

    // === Atomic rename: the single syscall that admits the package ===
    // This mirrors installSinglePackageToStore Step 4
    // Rename the staged directory into its final content-addressed path.
    try std.Io.Dir.renameAbsolute(staging_dir, final_store_path, path.currentIo());

    // Verify postconditions:
    // 1. Staging directory no longer exists (it was moved, not copied)
    try std.testing.expect(!store.storePathExists(staging_dir));

    // 2. Final store path now exists
    try std.testing.expect(store.storePathExists(final_store_path));

    // 3. Content is intact at the final path (rename preserves directory tree)
    const final_file = try std.fs.path.join(ctx.allocator, &.{ final_store_path, "usr", "bin", "hello" });
    defer ctx.allocator.free(final_file);
    var verify = try path.openExistingFile(final_file);
    defer verify.close(path.currentIo());
    var buf: [100]u8 = undefined;
    const n = try verify.readPositionalAll(path.currentIo(), &buf, 0);
    try std.testing.expectEqualStrings("#!/bin/sh\necho hello\n", buf[0..n]);

    // 4. Manifest marker is also present (whole tree moved atomically)
    const final_manifest = try std.fs.path.join(ctx.allocator, &.{ final_store_path, ".mere", "manifest.v1" });
    defer ctx.allocator.free(final_manifest);
    var mf = try path.openExistingFile(final_manifest);
    defer mf.close(path.currentIo());
    var mbuf: [20]u8 = undefined;
    const mn = try mf.readPositionalAll(path.currentIo(), &mbuf, 0);
    try std.testing.expectEqualStrings("MEREMFST", mbuf[0..mn]);
}

test "store admission publication failures retain the boundary and retries verify existing targets" {
    const th = @import("test_helpers.zig");
    defer fault_injection.clearForTest();
    var env = try th.createTestEnv();
    defer {
        env.cleanup();
        std.testing.allocator.destroy(env);
    }
    const ctx = &env.ctx;
    try ctx.acquireStoreLockForMutation();
    defer ctx.releaseStoreLock();
    const store_root = try std.fs.path.join(ctx.allocator, &.{ env.path, "mere", "store" });
    defer ctx.allocator.free(store_root);
    try path.ensureDirExists(store_root);

    const writeObject = struct {
        fn run(test_ctx: *Context, dir: []const u8, body: []const u8) ![]const u8 {
            const payload_path = try std.fs.path.join(test_ctx.allocator, &.{ dir, "payload" });
            defer test_ctx.allocator.free(payload_path);
            var payload = try path.makePathAndOpenFile(payload_path);
            defer payload.close(path.currentIo());
            try payload.writeStreamingAll(path.currentIo(), body);
            try writeProjectionForPackageDir(test_ctx, dir);
            return hash.calculateStoreContentHash(test_ctx.allocator, dir, null);
        }
    }.run;

    for (0..3) |case| {
        const staged = try ctx.allocator.print("{s}/.incoming/case-{d}", .{ store_root, case });
        defer ctx.allocator.free(staged);
        const final = try ctx.allocator.print("{s}/{s}-case-{d}", .{ store_root, repeat("a", 64), case });
        defer ctx.allocator.free(final);
        const expected_hash = try writeObject(ctx, staged, "original");
        defer ctx.allocator.free(expected_hash);
        switch (case) {
            0 => fault_injection.setForTest(.store_before_admission, .fail),
            1 => fault_injection.setForTest(.store_after_admission, .fail),
            else => publish.failNextDirectorySyncForTest(),
        }
        try std.testing.expectError(error.FileSystem, publishStagedStoreObject(ctx, staged, final, expected_hash));
        try mere.errors.expectExplained(ctx, error.FileSystem, .{});
        try std.testing.expectEqual(case == 0, store.storePathExists(staged));
        try std.testing.expectEqual(case != 0, store.storePathExists(final));

        // For post-publication errors this retries through the .exists policy;
        // for a pre-publication error this is a fresh admission.
        const retry_hash = try writeObject(ctx, staged, "original");
        defer ctx.allocator.free(retry_hash);
        try publishStagedStoreObject(ctx, staged, final, expected_hash);
        try std.testing.expect(!store.storePathExists(staged));
        try std.testing.expect(store.storePathExists(final));
        try store.removeObject(ctx, final);
    }

    // An existing, unhardened target is not trusted just because it exists.
    const staged = try std.fs.path.join(ctx.allocator, &.{ store_root, ".incoming", "mismatch" });
    defer ctx.allocator.free(staged);
    const final = try std.fs.path.join(ctx.allocator, &.{ store_root, repeat("b", 64) ++ "-mismatch" });
    defer ctx.allocator.free(final);
    const expected_hash = try writeObject(ctx, staged, "original");
    defer ctx.allocator.free(expected_hash);
    const bad_hash = try writeObject(ctx, final, "tampered");
    defer ctx.allocator.free(bad_hash);
    try std.testing.expectError(error.CorruptData, publishStagedStoreObject(ctx, staged, final, expected_hash));
    try std.testing.expect(!store.storePathExists(staged));
    try std.testing.expect(store.storePathExists(final));
    try std.testing.expectError(error.CorruptData, admitExistingStoreObject(ctx, final, expected_hash));
}

test "enforceRepoMetadataBinding rejects content hash mismatch" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }
    const ctx = &test_env.ctx;

    var pkg = package.Package.init(ctx);
    defer pkg.deinit();
    pkg.name = try ctx.allocator.dupe(u8, "pkgA");
    pkg.version = try ctx.allocator.dupe(u8, "1.0.0");
    pkg.release = 1;
    pkg.arch = try ctx.allocator.dupe(u8, th.host_arch);
    pkg.content_hash = try ctx.allocator.dupe(u8, repeat("a", 64));
    pkg.archive_hash = try ctx.allocator.dupe(u8, repeat("b", 64));

    var manifest_hash_bytes: [32]u8 = undefined;
    _ = try std.fmt.hexToBytes(&manifest_hash_bytes, repeat("b", 64));

    var parsed = ParsedManifest{
        .data = try ctx.allocator.dupe(u8, "x"),
        .manifest = .{
            .schema_version = 1,
            .created_at = 1706745600,
            .name = "pkgA",
            .version = "1.0.0",
            .release = 1,
            .arch = th.host_arch,
            .content_hash = manifest_hash_bytes,
        },
        .format = .v1,
    };
    errdefer parsed.deinit(ctx.allocator);

    var preverify = PreVerifyResult{
        .parsed = parsed,
        .manifest_content_hash = try ctx.allocator.dupe(u8, repeat("b", 64)),
        .archive_hash = try ctx.allocator.dupe(u8, repeat("b", 64)),
        .verifying_fingerprint = try ctx.allocator.dupe(u8, repeat("c", 64)),
    };
    defer preverify.deinit(ctx.allocator);

    const res = enforceRepoMetadataBinding(ctx, &pkg, &preverify, "pkgA-1.0.0");
    try std.testing.expectError(error.CorruptData, res);
}

test "enforceRepoMetadataBinding rejects manifest identity mismatch" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }
    const ctx = &test_env.ctx;

    var pkg = package.Package.init(ctx);
    defer pkg.deinit();
    pkg.name = try ctx.allocator.dupe(u8, "pkgA");
    pkg.version = try ctx.allocator.dupe(u8, "1.0.0");
    pkg.release = 1;
    pkg.arch = try ctx.allocator.dupe(u8, th.host_arch);
    pkg.content_hash = try ctx.allocator.dupe(u8, repeat("a", 64));
    pkg.archive_hash = try ctx.allocator.dupe(u8, repeat("b", 64));

    var hash_bytes: [32]u8 = undefined;
    _ = try std.fmt.hexToBytes(&hash_bytes, repeat("a", 64));

    var parsed = ParsedManifest{
        .data = try ctx.allocator.dupe(u8, "x"),
        .manifest = .{
            .schema_version = 1,
            .created_at = 1706745600,
            .name = "pkgB",
            .version = "1.0.0",
            .release = 1,
            .arch = th.host_arch,
            .content_hash = hash_bytes,
        },
        .format = .v1,
    };
    errdefer parsed.deinit(ctx.allocator);

    var preverify = PreVerifyResult{
        .parsed = parsed,
        .manifest_content_hash = try ctx.allocator.dupe(u8, repeat("a", 64)),
        .archive_hash = try ctx.allocator.dupe(u8, repeat("b", 64)),
        .verifying_fingerprint = try ctx.allocator.dupe(u8, repeat("c", 64)),
    };
    defer preverify.deinit(ctx.allocator);

    const res = enforceRepoMetadataBinding(ctx, &pkg, &preverify, "pkgA-1.0.0");
    try std.testing.expectError(error.CorruptData, res);
}

test "preVerifyManifest says when trusted fingerprints or the signer's key are missing" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }
    var ctx = test_env.ctx;

    var pkg = package.Package.init(&ctx);
    defer pkg.deinit();
    pkg.name = try ctx.allocator.dupe(u8, "sigtest");
    pkg.version = try ctx.allocator.dupe(u8, "1.0.0");
    pkg.release = 1;
    pkg.arch = try ctx.allocator.dupe(u8, th.host_arch);
    pkg.content_hash = try ctx.allocator.dupe(u8, "dummyhash");
    pkg.archive_hash = try ctx.allocator.dupe(u8, repeat("a", 64));

    const setup = try th.setupTestImport(&ctx, &pkg, test_env, "sigtest.tar");
    defer ctx.allocator.free(setup.db_path);
    defer ctx.allocator.free(setup.pkg_path);
    defer ctx.allocator.free(setup.secret_key_path);

    var repo_cache = try RepoCache.init(&ctx, "remote-no-trust", "file:///tmp/unused", &[_][]const u8{}, 100);
    defer repo_cache.deinit();

    const no_keys: []const sign.LoadedKey = &.{};
    const result = preVerifyManifest(&ctx, &repo_cache, setup.pkg_path, "sigtest-1.0.0", no_keys);
    try std.testing.expectError(error.SignatureInvalid, result);
    try errors.expectExplained(&ctx, error.SignatureInvalid, .{ .subject = "sigtest-1.0.0", .details = "no trusted fingerprints configured" });

    // Trusted, but the signer's key is not installed: the verifier's advice
    // reaches the user.
    var no_key_cache = try RepoCache.init(&ctx, "remote-no-key", "file:///tmp/unused", &[_][]const u8{repeat("a", 64)}, 100);
    defer no_key_cache.deinit();
    try std.testing.expectError(error.SignatureInvalid, preVerifyManifest(&ctx, &no_key_cache, setup.pkg_path, "sigtest-1.0.0", no_keys));
    try errors.expectExplained(&ctx, error.SignatureInvalid, .{ .subject = "sigtest-1.0.0", .details = "install the signer .pub into /mere/keys" });
    ctx.resetDiagnostics();
}

test "install mapInstallFsError preserves actionable classes" {
    try std.testing.expectEqual(error.OutOfMemory, mapInstallFsError(error.OutOfMemory));
    try std.testing.expectEqual(error.PermissionDenied, mapInstallFsError(error.AccessDenied));
    try std.testing.expectEqual(error.InvalidInput, mapInstallFsError(error.BadPathName));
    try std.testing.expectEqual(error.FileSystem, mapInstallFsError(error.FileNotFound));
}

test "install mapActivationError preserves actionable classes" {
    try std.testing.expectEqual(error.OutOfMemory, mapActivationError(activation.ActivationError.OutOfMemory));
    try std.testing.expectEqual(error.PermissionDenied, mapActivationError(activation.ActivationError.PermissionDenied));
    try std.testing.expectEqual(error.InvalidInput, mapActivationError(activation.ActivationError.InvalidInput));
    try std.testing.expectEqual(error.ConflictingProvision, mapActivationError(activation.ActivationError.DuplicateEtcTemplate));
    try std.testing.expectEqual(error.CorruptData, mapActivationError(activation.ActivationError.CorruptData));
    try std.testing.expectEqual(error.CorruptData, mapActivationError(activation.ActivationError.ManifestNotFound));
}

test "install mapGenerationError preserves actionable classes" {
    try std.testing.expectEqual(error.OutOfMemory, mapGenerationError(generation.GenerationError.OutOfMemory));
    try std.testing.expectEqual(error.PermissionDenied, mapGenerationError(generation.GenerationError.PermissionDenied));
    try std.testing.expectEqual(error.InvalidInput, mapGenerationError(generation.GenerationError.InvalidManifest));
    try std.testing.expectEqual(error.InvalidInput, mapGenerationError(generation.GenerationError.ParseError));
    try std.testing.expectEqual(error.FileSystem, mapGenerationError(generation.GenerationError.GenerationNotFound));
}

test "determineInstallTargetBehavior defers non-privileged system installs" {
    try std.testing.expectEqual(
        InstallTargetBehavior.store_only_system_deferred,
        determineInstallTargetBehavior("system", null, false),
    );
    try std.testing.expectEqual(
        InstallTargetBehavior.activate_profile,
        determineInstallTargetBehavior("system", null, true),
    );
}

test "loadCurrentGenerationPreferences reports corrupt current manifest details" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const ctx = &test_env.ctx;
    const allocator = ctx.allocator;
    const profile_dir = try std.fs.path.join(allocator, &.{ ctx.root_path, "mere", "profiles", "system" });
    defer allocator.free(profile_dir);
    try path.ensureDirExists(profile_dir);

    const gen_path = try std.fs.path.join(allocator, &.{ profile_dir, "gen-1" });
    defer allocator.free(gen_path);
    try path.ensureDirExists(gen_path);
    const manifest_path = try std.fs.path.join(allocator, &.{ gen_path, generation.MANIFEST_FILENAME });
    defer allocator.free(manifest_path);
    var manifest_file = try std.Io.Dir.createFileAbsolute(path.currentIo(), manifest_path, .{ .truncate = true });
    manifest_file.close(path.currentIo());

    var profile_handle = try std.Io.Dir.openDirAbsolute(path.currentIo(), profile_dir, .{});
    defer profile_handle.close(path.currentIo());
    try profile_handle.symLink(path.currentIo(), "gen-1", generation.CURRENT_SYMLINK, .{});

    try std.testing.expectError(error.InvalidInput, loadCurrentGenerationPreferences(ctx, "system"));
    try errors.expectExplained(ctx, error.InvalidInput, .{ .subject = "gen-1/profile.kdl", .details = "the generation manifest is empty" });
}

test "a build profile conflict names the packages and paths" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }
    const ctx = &test_env.ctx;
    const allocator = ctx.allocator;
    const store_root = try std.fs.path.join(allocator, &.{ ctx.root_path, "mere", "store" });
    defer allocator.free(store_root);

    // Package `aaa` provides as a file the path `bbb` needs as a directory.
    const names = [_][]const u8{ "aaa", "bbb" };
    const files = [_][]const u8{ "share/data", "share/data/item" };
    var packages: [names.len]generation.PackageEntry = undefined;
    var created: usize = 0;
    defer for (packages[0..created]) |entry| allocator.free(entry.store_path);
    for (names, files, &packages) |name, file_path, *entry| {
        const store_path = try std.fs.path.join(allocator, &.{ store_root, name });
        entry.* = .{
            .name = name,
            .version = "1.0",
            .release = 1,
            .arch = "x86_64",
            .store_path = store_path,
            .content_hash = "",
        };
        created += 1;
        const full_path = try std.fs.path.join(allocator, &.{ store_path, file_path });
        defer allocator.free(full_path);
        var file = try path.makePathAndOpenFile(full_path);
        file.close(path.currentIo());
        try writeProjectionForPackageDir(ctx, store_path);
    }

    const profile_path = try std.fs.path.join(allocator, &.{ test_env.path, "build-profile" });
    defer allocator.free(profile_path);
    try std.testing.expectError(
        error.ConflictingProvision,
        symlinkPackagesToProfile(ctx, profile_path, &packages, .install),
    );
    for ([_][]const u8{ "'aaa'", "'bbb'", "'share/data'", "'share/data/item'" }) |expected| {
        try errors.expectExplained(ctx, error.ConflictingProvision, .{ .subject = profile_path, .details = expected });
    }
}

fn writeProjectionForPackageDir(ctx: *Context, package_dir: []const u8) !void {
    var projection = try projection_index.deriveFromPayload(ctx, package_dir);
    defer projection.deinit();
    try projection_index.writeFile(ctx, package_dir, &projection);
}

fn writeProjectionPaths(ctx: *Context, package_dir: []const u8, paths: []const []const u8) !void {
    const allocator = ctx.allocator;
    var projection = projection_index.Data.init(allocator);
    defer projection.deinit();
    for (paths) |index_path| try projection.addPath(index_path);
    try projection.canonicalize();
    try projection_index.writeFile(ctx, package_dir, &projection);
}

fn finalizeTestPackageArchive(
    ctx: *mere.Context,
    pkg: *package.Package,
    staging_dir: []const u8,
    packages_dir: []const u8,
) ![]const u8 {
    const archive_temp = try std.fs.path.join(ctx.allocator, &.{ packages_dir, "package.tmp.pkg.tar.zst" });
    defer ctx.allocator.free(archive_temp);

    try archive.createPackageArchive(ctx, staging_dir, archive_temp);

    const archive_hash = try hash.calculateFileHash(ctx, archive_temp);
    defer ctx.allocator.free(archive_hash);

    if (pkg.archive_hash.len > 0) {
        ctx.allocator.free(pkg.archive_hash);
    }
    pkg.archive_hash = try ctx.allocator.dupe(u8, archive_hash);

    const archive_name = try pkg.canonicalArchiveName();
    defer ctx.allocator.free(archive_name);

    const archive_final = try std.fs.path.join(ctx.allocator, &.{ packages_dir, archive_name });
    errdefer ctx.allocator.free(archive_final);

    try std.Io.Dir.renameAbsolute(archive_temp, archive_final, path.currentIo());
    return archive_final;
}

/// Create a minimal signed package (name/version/deps) and insert it into
/// `repo`'s database. Shared by tests that need several interdependent
/// packages without repeating the full staging/manifest/sign dance per
/// package.
fn createSignedTestPackage(
    ctx: *mere.Context,
    repo: *Repository,
    staging_root: []const u8,
    packages_dir: []const u8,
    key_path: []const u8,
    name: []const u8,
    version: []const u8,
    deps: []const []const u8,
) !void {
    const th = @import("test_helpers.zig");
    try createSignedTestPackageForArch(ctx, repo, staging_root, packages_dir, key_path, name, version, deps, th.host_arch, null);
}

fn createSignedTestPackageForArch(
    ctx: *mere.Context,
    repo: *Repository,
    staging_root: []const u8,
    packages_dir: []const u8,
    key_path: []const u8,
    name: []const u8,
    version: []const u8,
    deps: []const []const u8,
    arch: []const u8,
    /// Paths to record in the projection index instead of the payload's.
    index_paths: ?[]const []const u8,
) !void {
    var pkg = package.Package.init(ctx);
    defer pkg.deinit();
    pkg.name = try ctx.allocator.dupe(u8, name);
    pkg.version = try ctx.allocator.dupe(u8, version);
    pkg.release = 1;
    pkg.arch = try ctx.allocator.dupe(u8, arch);

    const staging_name = try ctx.allocator.print("{s}-{s}", .{ name, version });
    defer ctx.allocator.free(staging_name);
    const staging = try std.fs.path.join(ctx.allocator, &.{ staging_root, staging_name });
    defer ctx.allocator.free(staging);
    try path.ensureDirExists(staging);

    // Filename includes the package name - these packages may all end up
    // merged into the same profile, and identical paths across packages
    // would collide when publishing the symlink tree. The content includes
    // the version so each version of a package has its own content hash.
    const file_txt_name = try ctx.allocator.print("{s}.txt", .{name});
    defer ctx.allocator.free(file_txt_name);
    const file_txt_path = try std.fs.path.join(ctx.allocator, &.{ staging, file_txt_name });
    defer ctx.allocator.free(file_txt_path);
    var file_txt = try path.makePathAndOpenFile(file_txt_path);
    try file_txt.writeStreamingAll(path.currentIo(), staging_name);
    file_txt.close(path.currentIo());

    const mere_dir_path = try std.fs.path.join(ctx.allocator, &.{ staging, manifest.META_DIR });
    defer ctx.allocator.free(mere_dir_path);
    try path.ensureDirExists(mere_dir_path);

    const content_hash = try hash.calculateStoreContentHash(ctx.allocator, staging, null);
    defer ctx.allocator.free(content_hash);
    var content_hash_bytes: [32]u8 = undefined;
    _ = std.fmt.hexToBytes(&content_hash_bytes, content_hash) catch unreachable;

    const pkg_manifest = manifest.PackageManifestV1{
        .schema_version = 1,
        .created_at = 1706745600,
        .release = 1,
        .arch = arch,
        .name = name,
        .version = version,
        .content_hash = content_hash_bytes,
    };

    const secret_key = try sign.SecretKey.loadFromFile(ctx, key_path);
    try manifest.writeManifest(ctx, staging, &pkg_manifest, &secret_key.key);
    if (index_paths) |paths| {
        try writeProjectionPaths(ctx, staging, paths);
    } else {
        try writeProjectionForPackageDir(ctx, staging);
    }

    pkg.content_hash = try ctx.allocator.dupe(u8, content_hash);
    const pkg_file = try finalizeTestPackageArchive(ctx, &pkg, staging, packages_dir);
    defer ctx.allocator.free(pkg_file);

    ctx.signing_key_path = key_path;
    const sig = try sign.signWithResolvedKey(ctx, pkg_file, null, null);
    const sig_len = sign.signature_len;
    const sig_buf = try ctx.allocator.alloc(u8, sig_len);
    std.mem.copyForwards(u8, sig_buf, sig[0..sig_len]);
    pkg.signature = sig_buf[0..sig_len];

    for (deps) |dep| {
        try pkg.addDependency(dep, package.DependencyType.elf_needed);
    }

    _ = try repo.db.insertPackageTransaction(&pkg, null);
}

/// Test fixtures shared with the CLI command tests. Not part of the supported
/// library API.
pub const test_support = struct {
    /// Lets a test delete a root it built with a raw `std.testing.tmpDir`:
    /// clears any immutable flag store hardening set and makes everything
    /// writable again. Without this, finalized store objects survive
    /// `tmp.cleanup()` and are left behind under `.zig-cache/tmp`.
    pub fn releaseRoot(ctx: *Context) void {
        _ = store.clearImmutable(ctx, ctx.root_path);
        @import("test_helpers.zig").makeWritable(ctx.root_path);
    }

    /// A signed `file://` repository registered in `ctx.configuration`. Its
    /// files live under `<root>/fixture-repo`, outside `<root>/mere`, so a
    /// `StateSnapshot` of the root never includes them.
    pub const Repo = struct {
        ctx: *Context,
        repo: Repository,
        repo_dir: []const u8,
        packages_dir: []const u8,
        staging_root: []const u8,
        key_path: []const u8,
        owns_configuration: bool,

        /// `ctx.home_dir` must point at a scratch directory: the public key is
        /// installed in `<home>/.mere/keys` so repository verification finds it.
        pub fn init(ctx: *Context) !Repo {
            const allocator = ctx.allocator;
            const home = ctx.home_dir orelse return error.InvalidInput;

            const repo_dir = try std.fs.path.join(allocator, &.{ ctx.root_path, "fixture-repo" });
            errdefer allocator.free(repo_dir);
            const packages_dir = try std.fs.path.join(allocator, &.{ repo_dir, "packages" });
            errdefer allocator.free(packages_dir);
            const staging_root = try std.fs.path.join(allocator, &.{ ctx.root_path, "fixture-staging" });
            errdefer allocator.free(staging_root);
            const key_path = try std.fs.path.join(allocator, &.{ repo_dir, "repo.key" });
            errdefer allocator.free(key_path);
            try path.ensureDirExists(packages_dir);
            try path.ensureDirExists(staging_root);

            const keypair = try sign.generateKeyPair();
            try keypair.secret_key.saveToFile(ctx, key_path);
            const keys_dir = try std.fs.path.join(allocator, &.{ home, ".mere", "keys" });
            defer allocator.free(keys_dir);
            try path.ensureDirExists(keys_dir);
            const pub_path = try std.fs.path.join(allocator, &.{ keys_dir, "fixture-repo.pub" });
            defer allocator.free(pub_path);
            try keypair.public_key.saveToFile(ctx, pub_path);

            var repo = try Repository.init(ctx, repo_dir, false);
            errdefer repo.deinit();

            const owns_configuration = ctx.configuration == null;
            if (owns_configuration) ctx.configuration = config_mod.Config.init(ctx, allocator);
            errdefer if (owns_configuration) {
                ctx.configuration.?.deinit();
                ctx.configuration = null;
            };

            const fingerprint = try keypair.public_key.fingerprint(allocator);
            defer allocator.free(fingerprint);
            var fps: std.ArrayList([]const u8) = .empty;
            try fps.append(allocator, try allocator.dupe(u8, fingerprint));
            const repo_url = try allocator.print("file://{s}", .{repo_dir});
            errdefer allocator.free(repo_url);
            try ctx.configuration.?.repos.append(allocator, config_mod.RepoConfig{
                .name = try allocator.dupe(u8, "fixture"),
                .url = repo_url,
                .priority = 100,
                .trusted_fingerprints = fps,
            });

            return .{
                .ctx = ctx,
                .repo = repo,
                .repo_dir = repo_dir,
                .packages_dir = packages_dir,
                .staging_root = staging_root,
                .key_path = key_path,
                .owns_configuration = owns_configuration,
            };
        }

        pub fn deinit(self: *Repo) void {
            const allocator = self.ctx.allocator;
            self.repo.deinit();
            if (self.owns_configuration) {
                if (self.ctx.configuration) |*cfg| cfg.deinit();
                self.ctx.configuration = null;
            }
            if (self.ctx.signing_key_path) |key| {
                if (key.ptr == self.key_path.ptr) self.ctx.signing_key_path = null;
            }
            allocator.free(self.repo_dir);
            allocator.free(self.packages_dir);
            allocator.free(self.staging_root);
            allocator.free(self.key_path);
        }

        /// Add a signed package. Call `publish` before the next resolution.
        pub fn addPackage(self: *Repo, name: []const u8, version: []const u8, deps: []const []const u8) !void {
            try createSignedTestPackage(self.ctx, &self.repo, self.staging_root, self.packages_dir, self.key_path, name, version, deps);
        }

        /// Like addPackage, for an artifact built for `arch`, such as "any".
        pub fn addPackageForArch(self: *Repo, name: []const u8, version: []const u8, deps: []const []const u8, arch: []const u8) !void {
            try createSignedTestPackageForArch(self.ctx, &self.repo, self.staging_root, self.packages_dir, self.key_path, name, version, deps, arch, null);
        }

        /// Sign the repository database in its current state.
        pub fn publish(self: *Repo) !void {
            const allocator = self.ctx.allocator;
            const db_path = try std.fs.path.join(allocator, &.{ self.repo_dir, "repo.db" });
            defer allocator.free(db_path);
            const sig_path = try std.fs.path.join(allocator, &.{ self.repo_dir, "repo.db.sig" });
            defer allocator.free(sig_path);
            self.ctx.signing_key_path = self.key_path;
            _ = try sign.writeSignatureFileWithResolver(self.ctx, db_path, sig_path, null, null);
        }
    };

    /// The version and content hash a named profile's current state selects
    /// for `name`, or null if it selects none. Both are owned by the caller.
    pub fn profileSelection(ctx: *Context, profile_name: []const u8, name: []const u8) !?struct { version: []u8, content_hash: []u8 } {
        var state = (try loadProfileState(ctx, profile_name)) orelse return null;
        defer state.deinit();
        for (state.packages.items) |pkg| {
            if (!std.mem.eql(u8, pkg.name, name)) continue;
            const version = try ctx.allocator.dupe(u8, pkg.version);
            errdefer ctx.allocator.free(version);
            return .{ .version = version, .content_hash = try ctx.allocator.dupe(u8, pkg.content_hash) };
        }
        return null;
    }

    /// Everything under `<root>/mere`: the store, profiles and generations,
    /// `current` selections, GC roots, and caches. Each entry records its kind,
    /// mode, size, and modification time, plus the content digest of files and
    /// the target of symlinks, so any write - including a temporary that was
    /// created and then removed, which changes its directory's mtime - shows up.
    pub const StateSnapshot = struct {
        allocator: std.mem.Allocator,
        entries: std.ArrayList([]u8) = .empty,

        pub fn capture(allocator: std.mem.Allocator, root_path: []const u8) !StateSnapshot {
            var snapshot = StateSnapshot{ .allocator = allocator };
            errdefer snapshot.deinit();

            const io = path.currentIo();
            const mere_dir = try std.fs.path.join(allocator, &.{ root_path, "mere" });
            defer allocator.free(mere_dir);
            var dir = std.Io.Dir.openDirAbsolute(io, mere_dir, .{ .iterate = true }) catch |err| switch (err) {
                error.FileNotFound => return snapshot,
                else => return err,
            };
            defer dir.close(io);

            try snapshot.add(dir, ".", .directory);
            var walker = try dir.walk(allocator);
            defer walker.deinit();
            while (try walker.next(io)) |entry| try snapshot.add(dir, entry.path, entry.kind);

            std.mem.sort([]u8, snapshot.entries.items, {}, struct {
                fn lessThan(_: void, a: []u8, b: []u8) bool {
                    return std.mem.order(u8, a, b) == .lt;
                }
            }.lessThan);
            return snapshot;
        }

        fn add(self: *StateSnapshot, dir: std.Io.Dir, rel_path: []const u8, kind: std.Io.File.Kind) !void {
            const io = path.currentIo();
            const stat = try dir.statFile(io, rel_path, .{ .follow_symlinks = false });
            var link_buf: [std.fs.max_path_bytes]u8 = undefined;
            var digest_hex: [64]u8 = undefined;
            const detail: []const u8 = switch (kind) {
                .sym_link => link_buf[0..try dir.readLink(io, rel_path, &link_buf)],
                .file => blk: {
                    const data = try dir.readFileAlloc(io, rel_path, self.allocator, .limited(64 * 1024 * 1024));
                    defer self.allocator.free(data);
                    var digest: [32]u8 = undefined;
                    std.crypto.hash.sha2.Sha256.hash(data, &digest, .{});
                    digest_hex = std.fmt.bytesToHex(digest, .lower);
                    break :blk &digest_hex;
                },
                else => "",
            };
            const line = try self.allocator.print("{s} {s} mode={o} size={d} mtime={d} {s}", .{
                rel_path,
                @tagName(kind),
                stat.permissions.toMode(),
                stat.size,
                stat.mtime.nanoseconds,
                detail,
            });
            errdefer self.allocator.free(line);
            try self.entries.append(self.allocator, line);
        }

        pub fn deinit(self: *StateSnapshot) void {
            for (self.entries.items) |line| self.allocator.free(line);
            self.entries.deinit(self.allocator);
        }

        pub fn equals(self: *const StateSnapshot, other: *const StateSnapshot) bool {
            if (self.entries.items.len != other.entries.items.len) return false;
            for (self.entries.items, other.entries.items) |a, b| {
                if (!std.mem.eql(u8, a, b)) return false;
            }
            return true;
        }

        /// Fail, printing the entries that differ, unless `after` matches.
        pub fn expectUnchanged(self: *const StateSnapshot, after: *const StateSnapshot) !void {
            if (self.equals(after)) return;
            var i: usize = 0;
            var j: usize = 0;
            while (i < self.entries.items.len or j < after.entries.items.len) {
                const order: std.math.Order = if (i == self.entries.items.len)
                    .gt
                else if (j == after.entries.items.len)
                    .lt
                else
                    std.mem.order(u8, self.entries.items[i], after.entries.items[j]);
                switch (order) {
                    .eq => {
                        i += 1;
                        j += 1;
                    },
                    .lt => {
                        std.debug.print("- {s}\n", .{self.entries.items[i]});
                        i += 1;
                    },
                    .gt => {
                        std.debug.print("+ {s}\n", .{after.entries.items[j]});
                        j += 1;
                    },
                }
            }
            return error.TestExpectedEqual;
        }
    };

    /// Records log lines so tests can compare a preview with the transaction
    /// summary a real operation reports.
    pub const CaptureEmitter = struct {
        emitter: ui.Emitter,
        allocator: std.mem.Allocator,
        lines: std.ArrayList([]const u8) = .empty,

        pub fn init(allocator: std.mem.Allocator) CaptureEmitter {
            return .{ .emitter = .{ .emitFn = onEmit }, .allocator = allocator };
        }

        pub fn deinit(self: *CaptureEmitter) void {
            self.clear();
            self.lines.deinit(self.allocator);
        }

        pub fn clear(self: *CaptureEmitter) void {
            for (self.lines.items) |line| self.allocator.free(line);
            self.lines.clearRetainingCapacity();
        }

        fn onEmit(emitter: *ui.Emitter, event: ui.Event) void {
            const self: *CaptureEmitter = @fieldParentPtr("emitter", emitter);
            self.capture(event) catch |err| std.debug.panic("failed to capture output: {s}", .{@errorName(err)});
        }

        fn capture(self: *CaptureEmitter, event: ui.Event) !void {
            var line: std.ArrayList(u8) = .empty;
            defer line.deinit(self.allocator);
            switch (event.kind) {
                .log_line => try line.appendSlice(self.allocator, event.message orelse return),
                .log_segments => for (event.data.log_segments) |segment| try line.appendSlice(self.allocator, segment.text),
                else => return,
            }
            const owned = try line.toOwnedSlice(self.allocator);
            errdefer self.allocator.free(owned);
            try self.lines.append(self.allocator, owned);
        }

        pub fn contains(self: *const CaptureEmitter, needle: []const u8) bool {
            for (self.lines.items) |line| {
                if (std.mem.indexOf(u8, line, needle) != null) return true;
            }
            return false;
        }

        /// The plan lines: one per changed package, then the unchanged
        /// count. Previews and real operations both report these.
        pub fn transactionLines(self: *const CaptureEmitter, allocator: std.mem.Allocator) ![]const []const u8 {
            var out: std.ArrayList([]const u8) = .empty;
            errdefer out.deinit(allocator);
            for (self.lines.items) |line| {
                var is_transaction = std.mem.startsWith(u8, line, "  ") and std.mem.endsWith(u8, line, " unchanged");
                inline for (@typeInfo(change_plan.Change).@"enum".field_names) |name| {
                    if (std.mem.startsWith(u8, line, "  " ++ name ++ " ")) is_transaction = true;
                }
                if (is_transaction) try out.append(allocator, line);
            }
            return out.toOwnedSlice(allocator);
        }
    };
};

// Regression: uninstall --cascade with multiple package names only cascaded
// the first one still required, then stopped checking entirely (a `break`
// exited the whole loop after one cascade round). A second requested
// removal that's still pulled in by a *different*, unrelated dependent
// silently survived with no error and no cascade. Fixed by looping to a
// fixed point: keep re-checking every requested name against the latest
// resolution until none of them remain.
test "uninstallPackagesFromConfig cascade handles multiple independently-required packages" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }
    const ctx = &test_env.ctx;
    const allocator = ctx.allocator;

    ctx.configuration = config_mod.Config.init(ctx, ctx.allocator);
    defer {
        if (ctx.configuration) |*cfg| cfg.deinit();
        ctx.configuration = null;
    }

    const repo_dir = try std.fs.path.join(allocator, &.{ test_env.path, "repo" });
    defer allocator.free(repo_dir);
    try path.ensureDirExists(repo_dir);

    const packages_dir = try std.fs.path.join(allocator, &.{ repo_dir, "packages" });
    defer allocator.free(packages_dir);
    try path.ensureDirExists(packages_dir);

    const staging_root = try std.fs.path.join(allocator, &.{ test_env.path, "staging" });
    defer allocator.free(staging_root);
    try path.ensureDirExists(staging_root);

    const keypair = try sign.generateKeyPair();
    const key_path = try std.fs.path.join(allocator, &.{ repo_dir, "repo.key" });
    defer allocator.free(key_path);
    try keypair.secret_key.saveToFile(ctx, key_path);

    var repo = try Repository.init(ctx, repo_dir, false);
    defer repo.deinit();

    // A and C are each independently required by a *different* other
    // package (E and F respectively) - neither depends on the other.
    try createSignedTestPackage(ctx, &repo, staging_root, packages_dir, key_path, "A", "1.0.0", &.{});
    try createSignedTestPackage(ctx, &repo, staging_root, packages_dir, key_path, "C", "1.0.0", &.{});
    try createSignedTestPackage(ctx, &repo, staging_root, packages_dir, key_path, "E", "1.0.0", &.{"A"});
    try createSignedTestPackage(ctx, &repo, staging_root, packages_dir, key_path, "F", "1.0.0", &.{"C"});

    const db_path = try std.fs.path.join(allocator, &.{ repo_dir, "repo.db" });
    defer allocator.free(db_path);
    const sig_path = try std.fs.path.join(allocator, &.{ repo_dir, "repo.db.sig" });
    defer allocator.free(sig_path);
    ctx.signing_key_path = key_path;
    _ = try sign.writeSignatureFileWithResolver(ctx, db_path, sig_path, null, null);

    // The public key must be discoverable by loadAllKeys() so
    // verifyWithTrustedFingerprints can match it against the fingerprint.
    const user_keys_dir = try std.fs.path.join(allocator, &.{ test_env.path, ".mere", "keys" });
    defer allocator.free(user_keys_dir);
    try path.ensureDirExists(user_keys_dir);
    const pubkey_path = try std.fs.path.join(allocator, &.{ user_keys_dir, "testrepo.pub" });
    defer allocator.free(pubkey_path);
    try keypair.public_key.saveToFile(ctx, pubkey_path);

    const fingerprint = try keypair.public_key.fingerprint(allocator);
    defer allocator.free(fingerprint);

    var fps: std.ArrayList([]const u8) = .empty;
    try fps.append(allocator, try allocator.dupe(u8, fingerprint));

    const repo_url = try allocator.print("file://{s}", .{repo_dir});
    defer allocator.free(repo_url);
    try ctx.configuration.?.repos.append(allocator, config_mod.RepoConfig{
        .name = try allocator.dupe(u8, "testrepo"),
        .url = try allocator.dupe(u8, repo_url),
        .priority = 100,
        .trusted_fingerprints = fps,
    });

    var http_client = try download.HttpTransferClient.init(ctx, "mere");
    defer download.HttpTransferClient.cleanupFn(ctx, http_client);
    const client = http_client.client();

    // Install all four as roots of a named profile.
    _ = try installPackagesFromConfig(ctx, &.{ "A", "C", "E", "F" }, client, "testprofile", .{});

    // Sanity: all four are actually present before we try to remove any.
    {
        const profile_dir = try getProfileDir(ctx, "testprofile");
        defer allocator.free(profile_dir);
        const root_path = try profile.getRootPath(allocator, profile_dir);
        defer allocator.free(root_path);
        const store_root = try std.fs.path.join(allocator, &.{ ctx.root_path, "mere", "store" });
        defer allocator.free(store_root);
        var before = try generation.readManifest(ctx, store_root, root_path);
        defer before.deinit();
        try std.testing.expectEqual(@as(usize, 4), before.packages.items.len);
    }

    // Without cascade the uninstall is refused, naming the dependent and
    // recording a refusal with a hint.
    try std.testing.expectError(error.RequiredByDependents, uninstallPackagesFromConfig(ctx, &.{"A"}, client, false, .automatic, "testprofile", false, true));
    const refusal = ctx.getDiagnosticContext();
    try std.testing.expectEqualStrings("A", refusal.subject.?);
    try std.testing.expectEqualStrings("required by E", refusal.details.?);
    try std.testing.expectEqual(mere.errors.Code.required_by_dependents, mere.errors.Code.of(refusal.err.?));
    try std.testing.expect(std.mem.indexOf(u8, refusal.hint.?, "--cascade") != null);

    // Uninstall A and C with cascade. Both E (depends on A) and F (depends
    // on C) must be cascaded away too - not just whichever is checked first.
    const result = try uninstallPackagesFromConfig(ctx, &.{ "A", "C" }, client, false, .automatic, "testprofile", true, false);
    defer if (result) |msg| allocator.free(msg);
    try std.testing.expect(result == null);

    const profile_dir = try getProfileDir(ctx, "testprofile");
    defer allocator.free(profile_dir);
    const root_path = try profile.getRootPath(allocator, profile_dir);
    defer allocator.free(root_path);
    const store_root = try std.fs.path.join(allocator, &.{ ctx.root_path, "mere", "store" });
    defer allocator.free(store_root);

    const after_opt = generation.readManifest(ctx, store_root, root_path);
    if (after_opt) |after_const| {
        var after = after_const;
        defer after.deinit();
        for (after.packages.items) |pkg| {
            inline for (.{ "A", "C", "E", "F" }) |removed| {
                try std.testing.expect(!std.mem.eql(u8, pkg.name, removed));
            }
        }
    } else |_| {
        // No manifest at all (everything removed) is also an acceptable
        // outcome.
    }
}

test "resolveInstalledProfile reports how installed packages depend on one another" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }
    const ctx = &test_env.ctx;
    const allocator = ctx.allocator;

    ctx.configuration = config_mod.Config.init(ctx, ctx.allocator);
    defer {
        if (ctx.configuration) |*cfg| cfg.deinit();
        ctx.configuration = null;
    }

    const repo_dir = try std.fs.path.join(allocator, &.{ test_env.path, "repo" });
    defer allocator.free(repo_dir);
    const packages_dir = try std.fs.path.join(allocator, &.{ repo_dir, "packages" });
    defer allocator.free(packages_dir);
    try path.ensureDirExists(packages_dir);
    const staging_root = try std.fs.path.join(allocator, &.{ test_env.path, "staging" });
    defer allocator.free(staging_root);
    try path.ensureDirExists(staging_root);

    const keypair = try sign.generateKeyPair();
    const key_path = try std.fs.path.join(allocator, &.{ repo_dir, "repo.key" });
    defer allocator.free(key_path);
    try keypair.secret_key.saveToFile(ctx, key_path);

    var repo = try Repository.init(ctx, repo_dir, false);
    defer repo.deinit();
    // app needs mid, which needs lib. Only app is asked for.
    try createSignedTestPackage(ctx, &repo, staging_root, packages_dir, key_path, "lib", "1.0.0", &.{});
    try createSignedTestPackage(ctx, &repo, staging_root, packages_dir, key_path, "mid", "1.0.0", &.{"lib"});
    try createSignedTestPackage(ctx, &repo, staging_root, packages_dir, key_path, "app", "1.0.0", &.{"mid"});

    const db_path = try std.fs.path.join(allocator, &.{ repo_dir, "repo.db" });
    defer allocator.free(db_path);
    const sig_path = try std.fs.path.join(allocator, &.{ repo_dir, "repo.db.sig" });
    defer allocator.free(sig_path);
    ctx.signing_key_path = key_path;
    _ = try sign.writeSignatureFileWithResolver(ctx, db_path, sig_path, null, null);

    const user_keys_dir = try std.fs.path.join(allocator, &.{ test_env.path, ".mere", "keys" });
    defer allocator.free(user_keys_dir);
    try path.ensureDirExists(user_keys_dir);
    const pubkey_path = try std.fs.path.join(allocator, &.{ user_keys_dir, "testrepo.pub" });
    defer allocator.free(pubkey_path);
    try keypair.public_key.saveToFile(ctx, pubkey_path);
    const fingerprint = try keypair.public_key.fingerprint(allocator);
    defer allocator.free(fingerprint);
    var fps: std.ArrayList([]const u8) = .empty;
    try fps.append(allocator, try allocator.dupe(u8, fingerprint));
    const repo_url = try allocator.print("file://{s}", .{repo_dir});
    defer allocator.free(repo_url);
    try ctx.configuration.?.repos.append(allocator, config_mod.RepoConfig{
        .name = try allocator.dupe(u8, "testrepo"),
        .url = try allocator.dupe(u8, repo_url),
        .priority = 100,
        .trusted_fingerprints = fps,
    });

    var http_client = try download.HttpTransferClient.init(ctx, "mere");
    defer download.HttpTransferClient.cleanupFn(ctx, http_client);
    const client = http_client.client();

    // The profile does not exist yet.
    try std.testing.expectError(error.ProfileNotFound, loadInstalledManifest(ctx, "testprofile"));
    try std.testing.expectEqual(mere.errors.Code.profile_not_found, mere.errors.Code.of(ctx.getDiagnosticContext().err.?));

    _ = try installPackagesFromConfig(ctx, &.{"app"}, client, "testprofile", .{});

    {
        var installed = try resolveInstalledProfile(ctx, (try loadInstalledManifest(ctx, "testprofile")).?, client);
        defer installed.deinit();
        try std.testing.expect(installed.matches_installed);
        try std.testing.expectEqual(@as(usize, 3), installed.manifest.packages.items.len);

        const sorted = installed.resolution.plan.sorted;
        const nodes = try allocator.alloc(mere.dependents.Node, sorted.len);
        defer allocator.free(nodes);
        for (sorted, nodes) |resolved, *node| node.* = .{ .name = resolved.pkg.name.?, .dependencies = resolved.dependency_names };
        var answer = try mere.dependents.explain(allocator, nodes, &.{"app"}, "lib");
        defer answer.deinit();
        try std.testing.expectEqual(@as(usize, 1), answer.needed_by.len);
        try std.testing.expectEqualStrings("mid", answer.needed_by[0]);
        try std.testing.expectEqual(@as(usize, 1), answer.chains.len);
        const chain = answer.chains[0];
        try std.testing.expectEqual(@as(usize, 3), chain.len);
        for ([_][]const u8{ "lib", "mid", "app" }, chain) |want, got| try std.testing.expectEqualStrings(want, got);
    }

    // The repository replaces the installed lib with another version. The
    // resolution takes the one offered, and says it no longer matches.
    try repo.db.deletePackage("lib", "1.0.0", 1, th.host_arch);
    try createSignedTestPackage(ctx, &repo, staging_root, packages_dir, key_path, "lib", "1.0.1", &.{});
    _ = try sign.writeSignatureFileWithResolver(ctx, db_path, sig_path, null, null);
    try refreshRepoCachesForTest(ctx, client);
    {
        var installed = try resolveInstalledProfile(ctx, (try loadInstalledManifest(ctx, "testprofile")).?, client);
        defer installed.deinit();
        try std.testing.expect(!installed.matches_installed);
    }

    // The repository drops app, the requested package, altogether. Nothing
    // can be resolved, and the failure says what was being attempted.
    try repo.db.deletePackage("app", "1.0.0", 1, th.host_arch);
    _ = try sign.writeSignatureFileWithResolver(ctx, db_path, sig_path, null, null);
    try refreshRepoCachesForTest(ctx, client);
    if (resolveInstalledProfile(ctx, (try loadInstalledManifest(ctx, "testprofile")).?, client)) |unexpected| {
        var installed = unexpected;
        installed.deinit();
        return error.TestUnexpectedResult;
    } else |_| {
        const frames = ctx.getDiagnosticContext().frameSlice();
        try std.testing.expect(frames.len > 0);
        try std.testing.expect(std.mem.startsWith(u8, frames[frames.len - 1], "resolving the profile's requested packages"));
    }
}

/// Fetch every configured repository's metadata into its cache again.
fn refreshRepoCachesForTest(ctx: *Context, client: download.TransferClient) !void {
    var repocaches = try repo_sources.createCaches(ctx, &ctx.configuration.?);
    defer {
        for (repocaches.items) |rc| {
            rc.deinit();
            ctx.allocator.destroy(rc);
        }
        repocaches.deinit(ctx.allocator);
    }
    var keys = try sign.loadAllKeys(ctx);
    defer {
        for (keys.items) |*key| key.deinit(ctx.allocator);
        keys.deinit(ctx.allocator);
    }
    var result = try repo_sync.synchronize(ctx, repocaches.items, client, .{ .policy = .force }, keys.items);
    defer result.deinit(ctx.allocator);
}

test "determineInstallTargetBehavior preserves explicit store-only and profile targets" {
    try std.testing.expectEqual(
        InstallTargetBehavior.store_only_requested,
        determineInstallTargetBehavior(null, null, false),
    );
    try std.testing.expectEqual(
        InstallTargetBehavior.activate_profile,
        determineInstallTargetBehavior("dev", null, false),
    );
    try std.testing.expectEqual(
        InstallTargetBehavior.activate_profile,
        determineInstallTargetBehavior("system", "/tmp/profile", false),
    );
}

test "setDirectoryReadOnly reports traversal permission failures" {
    if (std.os.linux.geteuid() == 0) return error.SkipZigTest;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(path.currentIo(), "restricted");
    {
        var restricted = try tmp.dir.openDir(path.currentIo(), "restricted", .{ .iterate = true });
        defer restricted.close(path.currentIo());
        try restricted.setPermissions(path.currentIo(), .fromMode(0o000));
    }
    // Restore through the parent: a mode-000 directory cannot itself be
    // opened to change its mode, so it would outlive tmp.cleanup().
    defer tmp.dir.setFilePermissions(path.currentIo(), "restricted", .fromMode(0o755), .{}) catch {};

    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_path_len = try tmp.dir.realPath(path.currentIo(), &buf);
    const root_path = buf[0..root_path_len];

    const result = setDirectoryReadOnly(std.testing.allocator, root_path);
    try std.testing.expectError(error.AccessDenied, result);
}

test "setDirectoryReadOnly finalizes files and directories without following symlinks" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = path.currentIo();

    try tmp.dir.createDirPath(io, "object/sub");
    var root = try tmp.dir.openDir(io, "object", .{ .iterate = true });
    defer root.close(io);
    var sub = try root.openDir(io, "sub", .{ .iterate = true });
    defer sub.close(io);
    var payload = try sub.createFile(io, "payload", .{});
    try payload.setPermissions(io, .fromMode(0o764));
    payload.close(io);
    var outside = try tmp.dir.createFile(io, "outside", .{});
    try outside.setPermissions(io, .fromMode(0o666));
    outside.close(io);

    var tmp_path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const tmp_path_len = try tmp.dir.realPath(io, &tmp_path_buf);
    const tmp_path = tmp_path_buf[0..tmp_path_len];
    var object_path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const object_path_len = try root.realPath(io, &object_path_buf);
    const object_path = object_path_buf[0..object_path_len];
    const outside_path = try std.fs.path.join(std.testing.allocator, &.{ tmp_path, "outside" });
    defer std.testing.allocator.free(outside_path);
    const link_path = try std.fs.path.join(std.testing.allocator, &.{ object_path, "outside-link" });
    defer std.testing.allocator.free(link_path);
    try std.Io.Dir.symLinkAbsolute(io, outside_path, link_path, .{});

    try setDirectoryReadOnly(std.testing.allocator, object_path);

    const root_stat = try root.stat(io);
    const sub_stat = try sub.stat(io);
    var finalized_payload = try sub.openFile(io, "payload", .{});
    defer finalized_payload.close(io);
    const payload_stat = try finalized_payload.stat(io);
    var untouched_outside = try tmp.dir.openFile(io, "outside", .{});
    defer untouched_outside.close(io);
    const outside_stat = try untouched_outside.stat(io);
    try std.testing.expectEqual(@as(std.posix.mode_t, 0), root_stat.permissions.toMode() & 0o222);
    try std.testing.expectEqual(@as(std.posix.mode_t, 0), sub_stat.permissions.toMode() & 0o222);
    try std.testing.expectEqual(@as(std.posix.mode_t, 0), payload_stat.permissions.toMode() & 0o222);
    try std.testing.expect(outside_stat.permissions.toMode() & 0o222 != 0);

    // Restore directory write bits so tmpDir cleanup can remove the tree.
    try root.setPermissions(io, .fromMode(root_stat.permissions.toMode() | 0o200));
    try sub.setPermissions(io, .fromMode(sub_stat.permissions.toMode() | 0o200));
}

test "setDirectoryReadOnly propagates an entry finalization failure before directories" {
    const TestState = struct {
        file_calls: usize = 0,
        directory_calls: usize = 0,

        fn apply(raw: ?*anyopaque, _: std.Io.Dir, _: []const u8, kind: ReadOnlyEntryKind) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            switch (kind) {
                .file => {
                    self.file_calls += 1;
                    return error.InjectedFinalizationFailure;
                },
                .directory => self.directory_calls += 1,
            }
        }
    };

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = path.currentIo();
    try tmp.dir.createDirPath(io, "object/sub");
    var file = try tmp.dir.createFile(io, "object/sub/payload", .{});
    file.close(io);
    var object = try tmp.dir.openDir(io, "object", .{ .iterate = true });
    defer object.close(io);
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const object_path_len = try object.realPath(io, &path_buf);

    var state = TestState{};
    try std.testing.expectError(
        error.InjectedFinalizationFailure,
        setDirectoryReadOnlyWithOptions(std.testing.allocator, path_buf[0..object_path_len], .{
            .context = &state,
            .apply_fn = TestState.apply,
        }),
    );
    try std.testing.expectEqual(@as(usize, 1), state.file_calls);
    try std.testing.expectEqual(@as(usize, 0), state.directory_calls);
}

test "finalizeAdmittedStoreObject makes unprivileged objects read-only" {
    if (store.isPrivileged()) return error.SkipZigTest;

    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }
    const ctx = &test_env.ctx;

    const install_dir = try std.fs.path.join(ctx.allocator, &.{ test_env.path, "mere", "store", repeat("d", 64) ++ "-pkg-1.0.0" });
    defer ctx.allocator.free(install_dir);
    try path.ensureDirExists(install_dir);

    try finalizeAdmittedStoreObject(ctx, install_dir, true);

    var dir = try std.Io.Dir.openDirAbsolute(path.currentIo(), install_dir, .{ .iterate = true });
    defer dir.close(path.currentIo());
    const stat = try dir.stat(path.currentIo());
    try std.testing.expectEqual(@as(std.posix.mode_t, 0), stat.permissions.toMode() & 0o222);
    try dir.setPermissions(path.currentIo(), .fromMode(stat.permissions.toMode() | 0o200));
}

// ── findTransitiveDependents ──────────────────────────────────────────────

fn dependentFixture(arena: std.mem.Allocator, name: []const u8, deps: []const []const u8) !resolver.ResolvedPackage {
    return .{
        .pkg = .{
            .ctx = undefined,
            .name = try arena.dupe(u8, name),
            .dependencies = undefined,
            .provisions = undefined,
            .content_hash = "",
        },
        .repocache = undefined,
        .install_order = 0,
        .scc_id = 0,
        .dependency_names = deps,
    };
}

test "findTransitiveDependents returns every ancestor of the target" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // app -> lib -> base, tool -> base, unrelated -> other
    const sorted = [_]resolver.ResolvedPackage{
        try dependentFixture(arena, "base", &.{}),
        try dependentFixture(arena, "lib", &.{"base"}),
        try dependentFixture(arena, "tool", &.{"base"}),
        try dependentFixture(arena, "app", &.{"lib"}),
        try dependentFixture(arena, "other", &.{}),
        try dependentFixture(arena, "unrelated", &.{"other"}),
    };
    var found = try findTransitiveDependents(std.testing.allocator, &sorted, "base");
    defer found.deinit();
    try std.testing.expectEqual(@as(u32, 3), found.count());
    try std.testing.expect(found.contains("lib"));
    try std.testing.expect(found.contains("tool"));
    try std.testing.expect(found.contains("app"));
    try std.testing.expect(!found.contains("unrelated"));
}

fn sweepDependents(allocator: std.mem.Allocator, sorted: []const resolver.ResolvedPackage) error{ OutOfMemory, TestExpectedEqual }!void {
    var found = findTransitiveDependents(allocator, sorted, "base") catch return error.OutOfMemory;
    defer found.deinit();
    // A swallowed allocation failure shows up as a smaller set, not an error,
    // so the result itself is checked: lib, tool and app all depend on base.
    if (found.count() != 3) return error.TestExpectedEqual;
}

test "findTransitiveDependents releases its allocations on every failure point" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const sorted = [_]resolver.ResolvedPackage{
        try dependentFixture(arena, "base", &.{}),
        try dependentFixture(arena, "lib", &.{"base"}),
        try dependentFixture(arena, "tool", &.{"base"}),
        try dependentFixture(arena, "app", &.{ "lib", "tool" }),
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, sweepDependents, .{@as([]const resolver.ResolvedPackage, &sorted)});
}

// The repo's own loop (see kdl.zig, build_orchestrator.zig): count allocations on a
// clean run, then inject a failure at each index. A call that still succeeds must
// return the same answer as the clean run; a smaller set means a failure was dropped.
test "findTransitiveDependents never returns a smaller set when an allocation fails" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const sorted = [_]resolver.ResolvedPackage{
        try dependentFixture(arena, "base", &.{}),
        try dependentFixture(arena, "lib", &.{"base"}),
        try dependentFixture(arena, "tool", &.{"base"}),
        try dependentFixture(arena, "app", &.{ "lib", "tool" }),
    };

    var counting = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var clean = try findTransitiveDependents(counting.allocator(), &sorted, "base");
    const expected = clean.count();
    clean.deinit();
    const total = counting.alloc_index;

    var idx: usize = 0;
    while (idx < total) : (idx += 1) {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = idx });
        if (findTransitiveDependents(failing.allocator(), &sorted, "base")) |found| {
            var mutable = found;
            defer mutable.deinit();
            try std.testing.expectEqual(expected, mutable.count());
        } else |_| {}
    }
}

test "admitExistingStoreObject verifies content before admitting an existing object" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }
    const ctx = &test_env.ctx;
    const io = path.currentIo();

    // Writes a single-payload object at `install_dir` and returns its
    // content identity, computed before any tampering.
    const writeObject = struct {
        fn run(test_ctx: *Context, dir_path: []const u8, body: []const u8) ![]const u8 {
            const payload_path = try std.fs.path.join(test_ctx.allocator, &.{ dir_path, "payload" });
            defer test_ctx.allocator.free(payload_path);
            var payload = try path.makePathAndOpenFile(payload_path);
            defer payload.close(path.currentIo());
            try payload.writeStreamingAll(path.currentIo(), body);
            try writeProjectionForPackageDir(test_ctx, dir_path);
            return hash.calculateStoreContentHash(test_ctx.allocator, dir_path, null);
        }
    }.run;

    // Tampered object: verification rejects it before admission hardens
    // anything, so it is left untouched and never acquires the trusted state.
    const tampered_dir = try std.fs.path.join(ctx.allocator, &.{ test_env.path, "mere", "store", repeat("7", 64) ++ "-pkg-1.0.0" });
    defer ctx.allocator.free(tampered_dir);
    const genuine_hash = try writeObject(ctx, tampered_dir, "original");
    defer ctx.allocator.free(genuine_hash);
    {
        const payload_path = try std.fs.path.join(ctx.allocator, &.{ tampered_dir, "payload" });
        defer ctx.allocator.free(payload_path);
        try std.Io.Dir.deleteFileAbsolute(io, payload_path);
        var payload = try path.makePathAndOpenFile(payload_path);
        defer payload.close(io);
        try payload.writeStreamingAll(io, "tampered");
    }
    // Rejected before hardening: the object is left exactly as it was, so it
    // never acquires the trusted, hardened state.
    try std.testing.expectError(error.CorruptData, admitExistingStoreObject(ctx, tampered_dir, genuine_hash));
    {
        var dir = try std.Io.Dir.openDirAbsolute(io, tampered_dir, .{});
        defer dir.close(io);
        const mode = (try dir.stat(io)).permissions.toMode();
        try std.testing.expect(mode & 0o200 != 0);
    }
    // A second admission must reject it again. This is the regression the
    // ordering prevents: a hardened object would be trusted without a check.
    try std.testing.expectError(error.CorruptData, admitExistingStoreObject(ctx, tampered_dir, genuine_hash));

    // Genuine object: verified and admitted, and finalized read-only.
    const genuine_dir = try std.fs.path.join(ctx.allocator, &.{ test_env.path, "mere", "store", repeat("6", 64) ++ "-pkg-1.0.0" });
    defer ctx.allocator.free(genuine_dir);
    const admitted_hash = try writeObject(ctx, genuine_dir, "original");
    defer ctx.allocator.free(admitted_hash);
    try admitExistingStoreObject(ctx, genuine_dir, admitted_hash);
    var dir = try std.Io.Dir.openDirAbsolute(io, genuine_dir, .{ .iterate = true });
    defer dir.close(io);
    const mode = (try dir.stat(io)).permissions.toMode();
    try std.testing.expectEqual(@as(std.posix.mode_t, 0), mode & 0o222);
    if (!store.isPrivileged()) try dir.setPermissions(io, .fromMode(mode | 0o200));
}

test "admitExistingStoreObject keeps an object whose verification after hardening fails without a mismatch" {
    // Only a privileged store hardens objects and verifies them a second time.
    if (!store.isPrivileged()) return error.SkipZigTest;
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }
    defer fault_injection.clearForTest();
    const ctx = &test_env.ctx;
    const io = path.currentIo();

    const object_dir = try std.fs.path.join(ctx.allocator, &.{ test_env.path, "mere", "store", repeat("5", 64) ++ "-pkg-1.0.0" });
    defer ctx.allocator.free(object_dir);
    const payload_path = try std.fs.path.join(ctx.allocator, &.{ object_dir, "payload" });
    defer ctx.allocator.free(payload_path);
    {
        var payload = try path.makePathAndOpenFile(payload_path);
        defer payload.close(io);
        try payload.writeStreamingAll(io, "original");
    }
    try writeProjectionForPackageDir(ctx, object_dir);
    const object_hash = try hash.calculateStoreContentHash(ctx.allocator, object_dir, null);
    defer ctx.allocator.free(object_hash);

    // A read failure in the second check is not a content mismatch: the
    // object is kept, and it is left untrusted so it is verified again.
    fault_injection.setForTest(.store_reverify_after_harden, .fail);
    try std.testing.expectError(error.FileSystem, admitExistingStoreObject(ctx, object_dir, object_hash));
    try mere.errors.expectExplained(ctx, error.FileSystem, .{});
    try std.Io.Dir.accessAbsolute(io, payload_path, .{});
    try std.testing.expect(store.needsContentVerification(object_dir));

    // The checkpoint is consumed, so the retry verifies and admits it.
    try admitExistingStoreObject(ctx, object_dir, object_hash);
    var dir = try std.Io.Dir.openDirAbsolute(io, object_dir, .{ .iterate = true });
    defer dir.close(io);
    const mode = (try dir.stat(io)).permissions.toMode();
    try std.testing.expectEqual(@as(std.posix.mode_t, 0), mode & 0o222);
    if (store.isPrivileged()) _ = store.clearImmutable(ctx, object_dir);
    try dir.setPermissions(io, .fromMode(mode | 0o200));
}

test "admitExistingStoreObject verifies an unprivileged existing object once" {
    if (store.isPrivileged()) return error.SkipZigTest;
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }
    defer fault_injection.clearForTest();
    const ctx = &test_env.ctx;
    const io = path.currentIo();

    const object_dir = try std.fs.path.join(ctx.allocator, &.{ test_env.path, "mere", "store", repeat("4", 64) ++ "-pkg-1.0.0" });
    defer ctx.allocator.free(object_dir);
    const payload_path = try std.fs.path.join(ctx.allocator, &.{ object_dir, "payload" });
    defer ctx.allocator.free(payload_path);
    {
        var payload = try path.makePathAndOpenFile(payload_path);
        defer payload.close(io);
        try payload.writeStreamingAll(io, "original");
    }
    try writeProjectionForPackageDir(ctx, object_dir);
    const object_hash = try hash.calculateStoreContentHash(ctx.allocator, object_dir, null);
    defer ctx.allocator.free(object_hash);

    // The second verification is never reached, so a failure injected there
    // does not fail admission and stays armed afterwards.
    fault_injection.setForTest(.store_reverify_after_harden, .fail);
    try admitExistingStoreObject(ctx, object_dir, object_hash);
    try std.testing.expectError(error.InjectedFailure, fault_injection.hit(.store_reverify_after_harden));

    var dir = try std.Io.Dir.openDirAbsolute(io, object_dir, .{ .iterate = true });
    defer dir.close(io);
    const mode = (try dir.stat(io)).permissions.toMode();
    try std.testing.expectEqual(@as(std.posix.mode_t, 0), mode & 0o222);
    try dir.setPermissions(io, .fromMode(mode | 0o200));
}

const DryRunTestEnv = struct {
    test_env: *@import("test_helpers.zig").TestEnv,
    repo: test_support.Repo,
    http_client: *download.HttpTransferClient,
    capture: test_support.CaptureEmitter,

    fn init() !*DryRunTestEnv {
        const th = @import("test_helpers.zig");
        const self = try std.testing.allocator.create(DryRunTestEnv);
        errdefer std.testing.allocator.destroy(self);
        self.test_env = try th.createTestEnv();
        errdefer {
            self.test_env.cleanup();
            std.testing.allocator.destroy(self.test_env);
        }
        const ctx = &self.test_env.ctx;
        self.repo = try test_support.Repo.init(ctx);
        errdefer self.repo.deinit();
        self.http_client = try download.HttpTransferClient.init(ctx, "mere");
        self.capture = test_support.CaptureEmitter.init(ctx.allocator);
        ctx.custom_emitter = &self.capture.emitter;
        return self;
    }

    fn deinit(self: *DryRunTestEnv) void {
        const ctx = &self.test_env.ctx;
        ctx.custom_emitter = null;
        self.capture.deinit();
        download.HttpTransferClient.cleanupFn(ctx, self.http_client);
        self.repo.deinit();
        self.test_env.cleanup();
        std.testing.allocator.destroy(self.test_env);
        std.testing.allocator.destroy(self);
    }

    fn context(self: *DryRunTestEnv) *Context {
        return &self.test_env.ctx;
    }

    fn client(self: *DryRunTestEnv) download.TransferClient {
        return self.http_client.client();
    }

    fn snapshot(self: *DryRunTestEnv) !test_support.StateSnapshot {
        return test_support.StateSnapshot.capture(self.context().allocator, self.context().root_path);
    }

    /// The transaction summary of the operation run since the last call.
    fn takeTransactionLines(self: *DryRunTestEnv) ![]const []const u8 {
        const allocator = self.context().allocator;
        const borrowed = try self.capture.transactionLines(allocator);
        defer allocator.free(borrowed);
        const owned = try allocator.alloc([]const u8, borrowed.len);
        var filled: usize = 0;
        errdefer {
            for (owned[0..filled]) |line| allocator.free(line);
            allocator.free(owned);
        }
        for (borrowed) |line| {
            owned[filled] = try allocator.dupe(u8, line);
            filled += 1;
        }
        self.capture.clear();
        return owned;
    }

    fn freeLines(self: *DryRunTestEnv, lines: []const []const u8) void {
        for (lines) |line| self.context().allocator.free(line);
        self.context().allocator.free(lines);
    }

    fn expectLines(expected: []const []const u8, actual: []const []const u8) !void {
        try std.testing.expectEqual(expected.len, actual.len);
        for (expected, actual) |e, a| try std.testing.expectEqualStrings(e, a);
    }

    fn profileVersion(self: *DryRunTestEnv, profile_name: []const u8, package_name: []const u8) !?[]const u8 {
        const allocator = self.context().allocator;
        const profile_dir = try getProfileDir(self.context(), profile_name);
        defer allocator.free(profile_dir);
        var current = (try loadCurrentManifest(self.context(), profile_name, profile_dir)) orelse return null;
        defer current.deinit();
        for (current.packages.items) |pkg| {
            if (std.mem.eql(u8, pkg.name, package_name)) return try allocator.dupe(u8, pkg.version);
        }
        return null;
    }
};

test "install refuses a package whose projection index differs from its payload" {
    const env = try DryRunTestEnv.init();
    defer env.deinit();
    const ctx = env.context();

    // The payload is `<name>.txt`. The index is not covered by the content
    // hash or the signed manifest, so only this check can catch it.
    const cases = [_]struct { name: []const u8, index: []const []const u8 }{
        .{ .name = "missing-path", .index = &.{} },
        .{ .name = "extra-path", .index = &.{ "extra-path.txt", "zzz" } },
        .{ .name = "wrong-path", .index = &.{"other.txt"} },
    };
    for (cases) |case| {
        try createSignedTestPackageForArch(
            ctx,
            &env.repo.repo,
            env.repo.staging_root,
            env.repo.packages_dir,
            env.repo.key_path,
            case.name,
            "1.0.0",
            &.{},
            @import("test_helpers.zig").host_arch,
            case.index,
        );
    }
    try env.repo.publish();

    for (cases) |case| {
        try std.testing.expectError(error.CorruptData, installPackagesFromConfig(ctx, &.{case.name}, env.client(), "work", .{}));
        try errors.expectExplained(ctx, error.CorruptData, .{ .details = "projection.v1 is missing or does not match the package payload" });
        ctx.resetDiagnostics();
        try std.testing.expect((try env.profileVersion("work", case.name)) == null);
    }
}

test "install repairs the projection index of an existing object" {
    // A privileged install hardens the object, which is then trusted as it is.
    if (store.isPrivileged()) return error.SkipZigTest;
    const env = try DryRunTestEnv.init();
    defer env.deinit();
    const ctx = env.context();
    const allocator = ctx.allocator;
    const verify = @import("verify.zig");
    const full_store = verify.VerifyOptions{ .verify_store = true, .verify_profiles = false, .verify_gc_roots = false, .full_hash = true };

    try env.repo.addPackage("A", "1.0.0", &.{});
    try env.repo.publish();
    _ = try installPackagesFromConfig(ctx, &.{"A"}, env.client(), "work", .{});
    const content_hash = try profileHash(ctx, "work", "A");
    defer allocator.free(content_hash);
    const object_dir = try store.constructStorePath(ctx, content_hash, "A", "1.0.0");
    defer allocator.free(object_dir);
    const index_path = try std.fs.path.join(allocator, &.{ object_dir, manifest.PROJECTION_FILENAME });
    defer allocator.free(index_path);

    for ([_]enum { wrong, missing }{ .wrong, .missing }, [_][]const u8{ "second", "third" }) |damage, profile_name| {
        store.makeTreeWritable(ctx, object_dir);
        switch (damage) {
            .wrong => try writeProjectionPaths(ctx, object_dir, &.{"other.txt"}),
            .missing => try std.Io.Dir.deleteFileAbsolute(path.currentIo(), index_path),
        }
        try setDirectoryReadOnly(allocator, object_dir);

        var damaged = try verify.verifyAll(ctx, full_store);
        defer damaged.deinit(allocator);
        try std.testing.expectEqual(@as(usize, 1), damaged.store_issues);

        _ = try installPackagesFromConfig(ctx, &.{"A"}, env.client(), profile_name, .{});
        const link = try std.fs.path.join(allocator, &.{ ctx.root_path, "mere", "profiles", profile_name, "current", "A.txt" });
        defer allocator.free(link);
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        _ = try std.Io.Dir.readLinkAbsolute(path.currentIo(), link, &buf);

        var repaired = try verify.verifyAll(ctx, full_store);
        defer repaired.deinit(allocator);
        try std.testing.expectEqual(@as(usize, 0), repaired.store_issues);
        const stat = try std.Io.Dir.cwd().statFile(path.currentIo(), index_path, .{});
        try std.testing.expectEqual(@as(std.posix.mode_t, 0), stat.permissions.toMode() & 0o222);
    }
}

test "install removes its staging directory when store admission fails" {
    const env = try DryRunTestEnv.init();
    defer env.deinit();
    const ctx = env.context();
    const io = path.currentIo();
    defer fault_injection.clearForTest();

    try env.repo.addPackage("A", "1.0.0", &.{});
    try env.repo.publish();

    fault_injection.setForTest(.store_before_admission, .fail);
    try std.testing.expectError(error.FileSystem, installPackagesFromConfig(ctx, &.{"A"}, env.client(), "work", .{}));
    try mere.errors.expectExplained(ctx, error.FileSystem, .{});

    const incoming = try std.fs.path.join(ctx.allocator, &.{ ctx.root_path, "mere", "store", ".incoming" });
    defer ctx.allocator.free(incoming);
    var dir = try std.Io.Dir.openDirAbsolute(io, incoming, .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    try std.testing.expectEqual(null, try it.next(io));

    ctx.resetDiagnostics();
    _ = try installPackagesFromConfig(ctx, &.{"A"}, env.client(), "work", .{});
}

test "applying profile specs records the requested packages and their constraints" {
    const env = try DryRunTestEnv.init();
    defer env.deinit();
    const ctx = env.context();

    try env.repo.addPackage("B", "1.0.0", &.{});
    try env.repo.addPackage("A", "1.0.0", &.{"B"});
    try env.repo.publish();

    const specs = [_]generation.PackageSpec{.{ .name = "A", .constraint_expr = ">=1" }};
    _ = try applyProfileSpecs(ctx, &specs, env.client(), "work");

    var state = try loadRequestedRootsState(ctx, "work");
    defer state.deinit(ctx.allocator);
    try std.testing.expectEqual(@as(usize, 1), state.packages.items.len);
    try std.testing.expectEqualStrings("A", state.packages.items[0].name);
    try std.testing.expectEqualStrings(">=1", state.packages.items[0].constraint_expr.?);

    // Recorded intent is what makes the profile upgradable.
    try env.repo.addPackage("A", "2.0.0", &.{"B"});
    try env.repo.publish();
    _ = try upgradePackagesFromConfig(ctx, &.{"A"}, env.client(), false, .automatic, "work", false);
    try expectProfileVersion(env, "work", "A", "2.0.0");
}

fn expectProfileVersion(env: *DryRunTestEnv, profile_name: []const u8, name: []const u8, expected: []const u8) !void {
    const version = (try env.profileVersion(profile_name, name)) orelse return error.TestUnexpectedResult;
    defer env.context().allocator.free(version);
    try std.testing.expectEqualStrings(expected, version);
}

fn profileHash(ctx: *Context, profile_name: []const u8, name: []const u8) ![]u8 {
    var state = (try loadProfileState(ctx, profile_name)) orelse return error.TestUnexpectedResult;
    defer state.deinit();
    for (state.packages.items) |pkg| {
        if (std.mem.eql(u8, pkg.name, name)) return ctx.allocator.dupe(u8, pkg.content_hash);
    }
    return error.TestUnexpectedResult;
}

test "applying profile specs makes the requested packages exactly the file's" {
    const env = try DryRunTestEnv.init();
    defer env.deinit();
    const ctx = env.context();

    try env.repo.addPackage("A", "1.0.0", &.{});
    try env.repo.addPackage("B", "1.0.0", &.{});
    try env.repo.publish();
    _ = try installPackagesFromConfig(ctx, &.{ "A", "B" }, env.client(), "work", .{});

    // B is requested by the profile but not by the file, so it goes.
    const only_a = [_]generation.PackageSpec{.{ .name = "A" }};
    _ = try applyProfileSpecs(ctx, &only_a, env.client(), "work");
    var state = try loadRequestedRootsState(ctx, "work");
    defer state.deinit(ctx.allocator);
    try std.testing.expectEqual(@as(usize, 1), state.packages.items.len);
    try std.testing.expectEqualStrings("A", state.packages.items[0].name);
    const b = try env.profileVersion("work", "B");
    try std.testing.expect(b == null);
}

test "applying profile specs moves unlocked entries and holds locked ones" {
    const env = try DryRunTestEnv.init();
    defer env.deinit();
    const ctx = env.context();

    try env.repo.addPackage("A", "1.0.0", &.{});
    try env.repo.addPackage("B", "1.0.0", &.{});
    try env.repo.publish();

    const loose = [_]generation.PackageSpec{ .{ .name = "A" }, .{ .name = "B" } };
    _ = try applyProfileSpecs(ctx, &loose, env.client(), "shell-x");
    const b_hash = try profileHash(ctx, "shell-x", "B");
    defer ctx.allocator.free(b_hash);

    try env.repo.addPackage("A", "2.0.0", &.{});
    try env.repo.addPackage("B", "2.0.0", &.{});
    try env.repo.publish();

    // A tracks the repository; B is locked to the artifact first selected.
    const mixed = [_]generation.PackageSpec{ .{ .name = "A" }, .{ .name = "B", .content_hash = b_hash } };
    _ = try applyProfileSpecs(ctx, &mixed, env.client(), "shell-x");
    try expectProfileVersion(env, "shell-x", "A", "2.0.0");
    try expectProfileVersion(env, "shell-x", "B", "1.0.0");

    var state = (try loadRequestedRootsState(ctx, "shell-x"));
    defer state.deinit(ctx.allocator);
    try std.testing.expectEqual(@as(usize, 2), state.packages.items.len);

    // Nothing changed: the profile is left as it is.
    env.capture.clear();
    _ = try applyProfileSpecs(ctx, &mixed, env.client(), "shell-x");
    try std.testing.expect(env.capture.contains("profile is already up to date"));
}

fn lockedEntry(locked: *const generation.GenerationManifest, name: []const u8) ?generation.PackageEntry {
    for (locked.packages.items) |entry| {
        if (std.mem.eql(u8, entry.name, name)) return entry;
    }
    return null;
}

fn relock(ctx: *Context, client: download.TransferClient, encoded: []const u8, mode: LockMode) !generation.GenerationManifest {
    const specs = try generation.parseProfilePackageSpecs(ctx.allocator, encoded);
    defer {
        for (specs) |*spec| spec.deinit(ctx.allocator);
        ctx.allocator.free(specs);
    }
    return lockPackageSpecs(ctx, specs, client, mode);
}

test "locking a profile file records state and keeps intent through reproduce and update" {
    const env = try DryRunTestEnv.init();
    defer env.deinit();
    const ctx = env.context();

    try env.repo.addPackage("B", "1.0.0", &.{});
    try env.repo.addPackage("A", "1.0.0", &.{"B"});
    try env.repo.addPackage("C", "1.0.0", &.{});
    try env.repo.publish();

    const specs = [_]generation.PackageSpec{
        .{ .name = "A", .constraint_expr = ">=1" },
        .{ .name = "C", .version = "1.0.0" },
    };
    var first = try lockPackageSpecs(ctx, &specs, env.client(), .reproduce);
    defer first.deinit();

    const a = lockedEntry(&first, "A").?;
    try std.testing.expect(a.requested);
    try std.testing.expectEqualStrings(">=1", a.constraint_expr.?);
    try std.testing.expectEqualStrings("1.0.0", a.version);
    try std.testing.expectEqual(@as(usize, 64), a.content_hash.len);
    const b = lockedEntry(&first, "B").?;
    try std.testing.expect(!b.requested);
    try std.testing.expectEqual(@as(?[]const u8, null), b.constraint_expr);
    // A bare version is recorded as the pin it is, so an update keeps it.
    try std.testing.expectEqualStrings("==1.0.0", lockedEntry(&first, "C").?.constraint_expr.?);

    const encoded = try first.encodeLock(ctx.allocator);
    defer ctx.allocator.free(encoded);
    try std.testing.expect(std.mem.indexOf(u8, encoded, "created-at") == null);

    try env.repo.addPackage("A", "2.0.0", &.{"B"});
    try env.repo.addPackage("C", "2.0.0", &.{});
    try env.repo.publish();

    // Reproducing a locked file selects exactly what it names, byte for byte.
    var again = try relock(ctx, env.client(), encoded, .reproduce);
    defer again.deinit();
    const encoded_again = try again.encodeLock(ctx.allocator);
    defer ctx.allocator.free(encoded_again);
    try std.testing.expectEqualStrings(encoded, encoded_again);

    // Updating resolves from intent: A moves within >=1, C stays pinned.
    var updated = try relock(ctx, env.client(), encoded, .update);
    defer updated.deinit();
    try std.testing.expectEqualStrings("2.0.0", lockedEntry(&updated, "A").?.version);
    try std.testing.expectEqualStrings(">=1", lockedEntry(&updated, "A").?.constraint_expr.?);
    try std.testing.expectEqualStrings("1.0.0", lockedEntry(&updated, "C").?.version);
    try std.testing.expect(!lockedEntry(&updated, "B").?.requested);
}

test "a lock its constraint excludes is resolved again, and a pin its constraint excludes is refused" {
    const env = try DryRunTestEnv.init();
    defer env.deinit();
    const ctx = env.context();

    try env.repo.addPackage("A", "1.0.0", &.{});
    try env.repo.addPackage("C", "1.0.0", &.{});
    try env.repo.publish();
    const intent = [_]generation.PackageSpec{.{ .name = "A", .constraint_expr = ">=1" }};
    var first = try lockPackageSpecs(ctx, &intent, env.client(), .reproduce);
    defer first.deinit();
    const old = lockedEntry(&first, "A").?;

    try env.repo.addPackage("A", "2.0.0", &.{});
    try env.repo.publish();

    // The constraint was edited past the locked version: reproducing the
    // file would ignore it, so apply and shell refuse the file, while lock
    // resolves the entry again from its constraint.
    const stale = [_]generation.PackageSpec{.{
        .name = "A",
        .version = old.version,
        .release = old.release,
        .content_hash = old.content_hash,
        .constraint_expr = ">=2",
    }};
    try std.testing.expectError(error.InvalidInput, requireConsistentSpecs(ctx, &stale, false));
    try std.testing.expectError(error.InvalidInput, applyProfileSpecs(ctx, &stale, env.client(), "work"));
    try requireConsistentSpecs(ctx, &stale, true);
    var relocked = try lockPackageSpecs(ctx, &stale, env.client(), .reproduce);
    defer relocked.deinit();
    try std.testing.expectEqualStrings("2.0.0", lockedEntry(&relocked, "A").?.version);
    try std.testing.expectEqualStrings(">=2", lockedEntry(&relocked, "A").?.constraint_expr.?);

    // A lock its constraint still allows is kept as it is.
    const held = [_]generation.PackageSpec{.{
        .name = "A",
        .version = old.version,
        .release = old.release,
        .content_hash = old.content_hash,
        .constraint_expr = ">=1",
    }};
    try requireConsistentSpecs(ctx, &held, false);
    var kept = try lockPackageSpecs(ctx, &held, env.client(), .reproduce);
    defer kept.deinit();
    try std.testing.expectEqualStrings("1.0.0", lockedEntry(&kept, "A").?.version);

    // A hand-written pin and constraint that disagree are two intents, so
    // nothing resolves them, not even lock.
    const conflicting = [_]generation.PackageSpec{.{ .name = "C", .version = "1.0.0", .constraint_expr = ">=2" }};
    try std.testing.expectError(error.InvalidInput, lockPackageSpecs(ctx, &conflicting, env.client(), .reproduce));
    try std.testing.expectError(error.InvalidInput, lockPackageSpecs(ctx, &conflicting, env.client(), .update));
}

test "resolving a stale lock again holds dependency locks only while the new resolution needs them" {
    const env = try DryRunTestEnv.init();
    defer env.deinit();
    const ctx = env.context();

    // B is built for any architecture and E for this machine's: a profile
    // entry does not record which, and both locks must hold.
    try env.repo.addPackageForArch("B", "1.0.0", &.{}, "any");
    try env.repo.addPackage("E", "1.0.0", &.{});
    try env.repo.addPackage("D", "1.0.0", &.{});
    try env.repo.addPackage("A", "1.0.0", &.{ "B", "D", "E" });
    try env.repo.publish();
    const intent = [_]generation.PackageSpec{.{ .name = "A", .constraint_expr = ">=1" }};
    var first = try lockPackageSpecs(ctx, &intent, env.client(), .reproduce);
    defer first.deinit();

    // A 2.0.0 needs B, C and E but no longer D; B and E have newer
    // versions too.
    try env.repo.addPackageForArch("B", "2.0.0", &.{}, "any");
    try env.repo.addPackage("E", "2.0.0", &.{});
    try env.repo.addPackage("C", "1.0.0", &.{});
    try env.repo.addPackage("A", "2.0.0", &.{ "B", "C", "E" });
    try env.repo.publish();

    // The file as locked, with A's constraint then raised past its lock.
    var specs: std.ArrayList(generation.PackageSpec) = .empty;
    defer specs.deinit(std.testing.allocator);
    for (first.packages.items) |pkg| {
        try specs.append(std.testing.allocator, .{
            .name = pkg.name,
            .version = pkg.version,
            .release = pkg.release,
            .content_hash = pkg.content_hash,
            .requested = pkg.requested,
            .constraint_expr = if (pkg.requested) ">=2" else null,
        });
    }
    var relocked = try lockPackageSpecs(ctx, specs.items, env.client(), .reproduce);
    defer relocked.deinit();
    try std.testing.expectEqualStrings("2.0.0", lockedEntry(&relocked, "A").?.version);
    try std.testing.expectEqualStrings("1.0.0", lockedEntry(&relocked, "B").?.version);
    try std.testing.expectEqualStrings("1.0.0", lockedEntry(&relocked, "E").?.version);
    try std.testing.expect(!lockedEntry(&relocked, "C").?.requested);
    try std.testing.expect(lockedEntry(&relocked, "D") == null);
}

test "an entry without a recorded release is consistent if any release of its version fits" {
    const fits = [_]generation.PackageSpec{
        .{ .name = "A", .version = "1.0.0", .constraint_expr = "==1.0.0-2" },
        .{ .name = "A", .version = "1.0.0", .constraint_expr = ">1.0.0-3,<1.0.0-5" },
        .{ .name = "A", .version = "1.0.0", .constraint_expr = "!=1.0.0-1" },
        .{ .name = "A", .version = "1.0.0", .constraint_expr = ">=1" },
    };
    for (fits) |spec| try std.testing.expect(!contradictsConstraint(spec));
    const excluded = [_]generation.PackageSpec{
        .{ .name = "A", .version = "1.0.0", .constraint_expr = ">1.0.0-3,<1.0.0-4" },
        .{ .name = "A", .version = "1.0.0", .constraint_expr = ">=2" },
        .{ .name = "A", .version = "1.0.0", .release = 1, .constraint_expr = "==1.0.0-2" },
        // More clauses naming releases than any fixed limit would hold.
        .{ .name = "A", .version = "1.0.0", .constraint_expr = "!=1.0.0-11,!=1.0.0-12,!=1.0.0-13,!=1.0.0-14,!=1.0.0-15,!=1.0.0-16,!=1.0.0-17,!=1.0.0-18,!=1.0.0-19,!=1.0.0-20,>1.0.0-3,<1.0.0-4" },
    };
    for (excluded) |spec| try std.testing.expect(contradictsConstraint(spec));
}

test "updating a lock drops dependencies no requested package needs" {
    const env = try DryRunTestEnv.init();
    defer env.deinit();
    const ctx = env.context();

    try env.repo.addPackage("B", "1.0.0", &.{});
    try env.repo.addPackage("A", "1.0.0", &.{"B"});
    try env.repo.publish();
    const specs = [_]generation.PackageSpec{.{ .name = "A" }};
    var first = try lockPackageSpecs(ctx, &specs, env.client(), .reproduce);
    defer first.deinit();
    try std.testing.expect(lockedEntry(&first, "B") != null);

    try env.repo.addPackage("A", "2.0.0", &.{});
    try env.repo.publish();
    const encoded = try first.encodeLock(ctx.allocator);
    defer ctx.allocator.free(encoded);
    var updated = try relock(ctx, env.client(), encoded, .update);
    defer updated.deinit();
    try std.testing.expectEqualStrings("2.0.0", lockedEntry(&updated, "A").?.version);
    try std.testing.expectEqual(@as(?generation.PackageEntry, null), lockedEntry(&updated, "B"));
}

// Regression for #121: install --dry-run used to realize the profile anyway,
// admitting packages and publishing the named-profile generation.
test "install dry-run into an empty named profile changes nothing and previews the real install" {
    const env = try DryRunTestEnv.init();
    defer env.deinit();
    const ctx = env.context();

    try env.repo.addPackage("B", "1.0.0", &.{});
    try env.repo.addPackage("A", "1.0.0", &.{"B"});
    try env.repo.publish();

    const profiles_dir = try std.fs.path.join(ctx.allocator, &.{ ctx.root_path, "mere", "profiles" });
    defer ctx.allocator.free(profiles_dir);
    ctx.allocator.free(try profile.createProfile(ctx, profiles_dir, "empty"));

    var before = try env.snapshot();
    defer before.deinit();
    env.capture.clear();

    const outcome = try installPackagesFromConfig(ctx, &.{"A"}, env.client(), "empty", .{ .dry_run = true });
    try std.testing.expectEqual(InstallCommandOutcome.completed, outcome);
    try std.testing.expect(env.capture.contains("dry run: no changes made"));

    var after = try env.snapshot();
    defer after.deinit();
    try before.expectUnchanged(&after);

    const preview = try env.takeTransactionLines();
    defer env.freeLines(preview);
    try std.testing.expect(preview.len > 0);

    _ = try installPackagesFromConfig(ctx, &.{"A"}, env.client(), "empty", .{});
    const real = try env.takeTransactionLines();
    defer env.freeLines(real);
    try DryRunTestEnv.expectLines(preview, real);

    var installed = try env.snapshot();
    defer installed.deinit();
    try std.testing.expect(!before.equals(&installed));
    const version = (try env.profileVersion("empty", "A")).?;
    defer ctx.allocator.free(version);
    try std.testing.expectEqualStrings("1.0.0", version);
}

test "install dry-run into a populated profile holds unrelated packages and previews the real install" {
    const env = try DryRunTestEnv.init();
    defer env.deinit();
    const ctx = env.context();

    try env.repo.addPackage("A", "1.0.0", &.{});
    try env.repo.addPackage("C", "1.0.0", &.{});
    try env.repo.addPackage("D", "1.0.0", &.{});
    try env.repo.publish();
    _ = try installPackagesFromConfig(ctx, &.{ "A", "C" }, env.client(), "work", .{});

    // A newer A must not be picked up when only D is requested.
    try env.repo.addPackage("A", "2.0.0", &.{});
    try env.repo.publish();

    var before = try env.snapshot();
    defer before.deinit();
    env.capture.clear();

    _ = try installPackagesFromConfig(ctx, &.{"D"}, env.client(), "work", .{ .dry_run = true });
    var after = try env.snapshot();
    defer after.deinit();
    try before.expectUnchanged(&after);

    const preview = try env.takeTransactionLines();
    defer env.freeLines(preview);
    try DryRunTestEnv.expectLines(&.{ "  add  D  1.0.0-1", "  2 unchanged" }, preview);

    _ = try installPackagesFromConfig(ctx, &.{"D"}, env.client(), "work", .{});
    const real = try env.takeTransactionLines();
    defer env.freeLines(real);
    try DryRunTestEnv.expectLines(preview, real);

    const version = (try env.profileVersion("work", "A")).?;
    defer ctx.allocator.free(version);
    try std.testing.expectEqualStrings("1.0.0", version);
}

test "install dry-run for the system profile and the store alone changes nothing" {
    const env = try DryRunTestEnv.init();
    defer env.deinit();
    const ctx = env.context();

    try env.repo.addPackage("B", "1.0.0", &.{});
    try env.repo.addPackage("A", "1.0.0", &.{"B"});
    try env.repo.addPackage("C", "1.0.0", &.{});
    try env.repo.publish();
    // Put A and B in the store so the preview can tell present from missing.
    _ = try installPackagesFromConfig(ctx, &.{"A"}, env.client(), "seed", .{});

    var before = try env.snapshot();
    defer before.deinit();
    env.capture.clear();

    // The system profile's target depends on privilege: as root it is
    // activated (in this scratch root), otherwise activation is deferred and
    // only the store would change. Neither may happen in a dry run.
    const system_outcome = try installPackagesFromConfig(ctx, &.{ "A", "C" }, env.client(), "system", .{ .dry_run = true });
    if (store.isPrivileged()) {
        try std.testing.expectEqual(InstallCommandOutcome.completed, system_outcome);
        try std.testing.expect(env.capture.contains("  add "));
    } else {
        try std.testing.expectEqual(InstallCommandOutcome.store_only_system_activation_deferred, system_outcome);
        try std.testing.expect(env.capture.contains("store additions: C"));
        try std.testing.expect(env.capture.contains("2 already in store"));
        try std.testing.expect(env.capture.contains("system activation would be deferred"));
        // The request-only resolution must not be reported as a profile diff.
        try std.testing.expect(!env.capture.contains("  remove "));
    }
    env.capture.clear();

    _ = try installPackagesFromConfig(ctx, &.{"C"}, env.client(), null, .{ .dry_run = true });
    try std.testing.expect(env.capture.contains("store additions: C"));

    var after = try env.snapshot();
    defer after.deinit();
    try before.expectUnchanged(&after);
}

test "upgrade dry-run changes nothing and previews the real upgrade" {
    const env = try DryRunTestEnv.init();
    defer env.deinit();
    const ctx = env.context();

    try env.repo.addPackage("A", "1.0.0", &.{});
    try env.repo.addPackage("B", "1.0.0", &.{});
    try env.repo.publish();
    _ = try installPackagesFromConfig(ctx, &.{ "A", "B" }, env.client(), "work", .{});
    try env.repo.addPackage("A", "2.0.0", &.{});
    try env.repo.publish();

    var before = try env.snapshot();
    defer before.deinit();
    env.capture.clear();

    _ = try upgradePackagesFromConfig(ctx, &.{"A"}, env.client(), false, .automatic, "work", true);
    var after = try env.snapshot();
    defer after.deinit();
    try before.expectUnchanged(&after);

    const preview = try env.takeTransactionLines();
    defer env.freeLines(preview);
    try DryRunTestEnv.expectLines(&.{ "  upgrade  A  1.0.0-1 → 2.0.0-1", "  1 unchanged" }, preview);

    _ = try upgradePackagesFromConfig(ctx, &.{"A"}, env.client(), false, .automatic, "work", false);
    const real = try env.takeTransactionLines();
    defer env.freeLines(real);
    try DryRunTestEnv.expectLines(preview, real);

    const version = (try env.profileVersion("work", "A")).?;
    defer ctx.allocator.free(version);
    try std.testing.expectEqualStrings("2.0.0", version);
}

test "uninstall dry-run changes nothing and previews the real uninstall" {
    const env = try DryRunTestEnv.init();
    defer env.deinit();
    const ctx = env.context();

    try env.repo.addPackage("A", "1.0.0", &.{});
    try env.repo.addPackage("C", "1.0.0", &.{});
    try env.repo.publish();
    _ = try installPackagesFromConfig(ctx, &.{ "A", "C" }, env.client(), "work", .{});

    var before = try env.snapshot();
    defer before.deinit();
    env.capture.clear();

    const dry_message = try uninstallPackagesFromConfig(ctx, &.{"C"}, env.client(), false, .automatic, "work", false, true);
    try std.testing.expect(dry_message == null);
    var after = try env.snapshot();
    defer after.deinit();
    try before.expectUnchanged(&after);

    const preview = try env.takeTransactionLines();
    defer env.freeLines(preview);
    try DryRunTestEnv.expectLines(&.{ "  remove  C  1.0.0-1", "  1 unchanged" }, preview);

    const real_message = try uninstallPackagesFromConfig(ctx, &.{"C"}, env.client(), false, .automatic, "work", false, false);
    try std.testing.expect(real_message == null);
    const real = try env.takeTransactionLines();
    defer env.freeLines(real);
    try DryRunTestEnv.expectLines(preview, real);

    // Removing the last requested root takes a different path.
    var before_last = try env.snapshot();
    defer before_last.deinit();
    const last_message = try uninstallPackagesFromConfig(ctx, &.{"A"}, env.client(), false, .automatic, "work", false, true);
    try std.testing.expect(last_message == null);
    var after_last = try env.snapshot();
    defer after_last.deinit();
    try before_last.expectUnchanged(&after_last);
    const last_preview = try env.takeTransactionLines();
    defer env.freeLines(last_preview);
    try DryRunTestEnv.expectLines(&.{"  remove  A  1.0.0-1"}, last_preview);

    // The real removal reports the same plan.
    const last_real_message = try uninstallPackagesFromConfig(ctx, &.{"A"}, env.client(), false, .automatic, "work", false, false);
    try std.testing.expect(last_real_message == null);
    const last_real = try env.takeTransactionLines();
    defer env.freeLines(last_real);
    try DryRunTestEnv.expectLines(last_preview, last_real);
}

test "a plan lists each changed package in aligned columns with versions and reasons" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }
    const ctx = &test_env.ctx;
    var capture = test_support.CaptureEmitter.init(std.testing.allocator);
    defer capture.deinit();
    ctx.custom_emitter = &capture.emitter;
    defer ctx.custom_emitter = null;

    const current = [_]change_plan.Member{
        .{ .name = "python", .version = "3.12.4", .release = 1, .content_hash = "py-old", .requested = true },
        .{ .name = "zlib", .version = "1.3.1", .release = 2, .content_hash = "z-a", .requested = false },
        .{ .name = "gdbm", .version = "1.23", .release = 1, .content_hash = "gdbm", .requested = false },
        .{ .name = "git", .version = "2.47.0", .release = 1, .content_hash = "git", .requested = true },
    };
    const next = [_]change_plan.Member{
        .{ .name = "python", .version = "3.12.6", .release = 1, .content_hash = "py-new", .requested = true, .dependency_names = &.{ "libffi", "zlib" } },
        .{ .name = "libffi", .version = "3.4.6", .release = 1, .content_hash = "ffi", .requested = false },
        .{ .name = "zlib", .version = "1.3.1", .release = 2, .content_hash = "z-b", .requested = false },
        .{ .name = "git", .version = "2.47.0", .release = 1, .content_hash = "git", .requested = true, .dependency_names = &.{"zlib"} },
    };
    var plan = try change_plan.planChange(std.testing.allocator, &current, &next);
    defer plan.deinit();
    try emitPlan(ctx, .upgrade, &plan);

    const lines = try capture.transactionLines(std.testing.allocator);
    defer std.testing.allocator.free(lines);
    try DryRunTestEnv.expectLines(&.{
        "  add      libffi  3.4.6-1              needed by python",
        "  upgrade  python  3.12.4-1 → 3.12.6-1",
        "  replace  zlib    1.3.1-2              different build of the same version",
        "  remove   gdbm    1.23-1               no longer needed",
        "  1 unchanged",
    }, lines);
}

test "storeObjectExists tells a missing object from one it cannot check" {
    var ctx = Context.init(std.testing.allocator, "/test");
    defer ctx.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = path.currentIo();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = buf[0..try tmp.dir.realPath(io, &buf)];
    const object = try std.fs.path.join(std.testing.allocator, &.{ base, "object" });
    defer std.testing.allocator.free(object);

    try std.testing.expect(!try storeObjectExists(&ctx, object));
    try std.testing.expect(try storeObjectExists(&ctx, base));
    // A link to itself cannot be resolved by any user, root included.
    try tmp.dir.symLink(io, "object", "object", .{});
    try std.testing.expectError(error.FileSystem, storeObjectExists(&ctx, object));
    try errors.expectExplained(&ctx, error.FileSystem, .{ .subject = object, .details = "SymLinkLoop" });
}

test "a package argument that cannot be parsed is named" {
    var ctx = Context.init(std.testing.allocator, "/test");
    defer ctx.deinit();
    try std.testing.expectError(error.InvalidInput, parseInstallRootRequirements(&ctx, &.{ "jq", "curl>=" }));
    try errors.expectExplained(&ctx, error.InvalidInput, .{ .subject = "curl>=", .details = "version constraint" });
}

test "install and uninstall say what is wrong with the repository configuration" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }
    const ctx = &test_env.ctx;
    ctx.configuration = config_mod.Config.init(ctx, ctx.allocator);
    defer {
        ctx.configuration.?.deinit();
        ctx.configuration = null;
    }
    try ctx.configuration.?.repos.append(ctx.allocator, .{
        .name = try ctx.allocator.dupe(u8, "main"),
        .url = try ctx.allocator.dupe(u8, "not-a-url"),
        .priority = 1,
        .trusted_fingerprints = .empty,
    });
    var dummy = th.DummyClient.init(ctx.allocator);
    defer dummy.deinit();
    var vt: download.TransferClient.VTable = .{ .download_file = th.dummy_download_file };
    const client = download.TransferClient{ .ptr = @ptrCast(&dummy), .vtable = &vt };

    try std.testing.expectError(error.InvalidConfig, installPackagesFromConfig(ctx, &.{"jq"}, client, "dev", .{}));
    try errors.expectExplained(ctx, error.InvalidConfig, .{ .subject = "not-a-url", .details = "invalid repository url" });
    ctx.resetDiagnostics();
    try std.testing.expectError(error.InvalidConfig, uninstallPackagesFromConfig(ctx, &.{"jq"}, client, false, .automatic, "dev", false, false));
    try errors.expectExplained(ctx, error.InvalidConfig, .{ .subject = "not-a-url", .details = "invalid repository url" });
}

test "isResolvedPackageInStore blames the repository for a malformed content hash" {
    var ctx = Context.init(std.testing.allocator, "/test");
    defer ctx.deinit();
    var pkg = package.Package.init(&ctx);
    defer pkg.deinit();
    pkg.name = try ctx.allocator.dupe(u8, "jq");
    pkg.version = try ctx.allocator.dupe(u8, "1.0");
    pkg.content_hash = try ctx.allocator.dupe(u8, "not-a-hash");
    // Only the package is read.
    var resolved: resolver.ResolvedPackage = undefined;
    resolved.pkg = pkg;
    try std.testing.expectError(error.InvalidInput, isResolvedPackageInStore(&ctx, &resolved));
    try errors.expectExplained(&ctx, error.InvalidInput, .{ .subject = "jq", .details = "malformed content hash" });
}

test "an install that cannot sync a repository says why" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }
    const ctx = &test_env.ctx;
    var cache = try RepoCache.init(ctx, "main", "https://repo.example.com/main", &.{}, 100);
    defer cache.deinit();
    var caches = [_]*RepoCache{&cache};
    var unused: u8 = 0;
    const client = download.TransferClient{ .ptr = &unused, .vtable = &.{ .download_file = th.failing_download_file } };

    try std.testing.expectError(error.Network, resolveProfile(ctx, &caches, &.{}, &.{}, client, .force));
    try errors.expectExplained(ctx, error.Network, .{
        .subject = "main",
        .details = "repository synchronization failed: https://repo.example.com/main/repo.db: HTTP 404",
    });
}
