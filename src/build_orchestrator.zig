/// Build execution coordinator.
///
/// `planBuild()` prepares a workspace, sources, and environment for a recipe.
/// `executeBuild()` runs the remaining build stages and returns a `BuildResult`.
///
/// `BuildResult` owns duplicated `packages_created` buffers.
/// Call `BuildResult.deinit()` when finished.
const std = @import("std");
const mere = @import("mere.zig");
const download = @import("download.zig");
const recipe = @import("recipe.zig");
const workspace_manager = @import("workspace_manager.zig");
const errors = @import("errors.zig");
const hash = @import("hash.zig");
const source_manager = @import("source_manager.zig");
const source_unpacker = @import("source_unpacker.zig");
const artifact_model = @import("build_orchestrator/artifact_model.zig");
const build_environment = @import("build_orchestrator/environment.zig");
const package_staging = @import("package_staging.zig");
const packaging = @import("packaging.zig");
const config_mod = @import("config.zig");
const repo_sources = @import("repo_sources.zig");
const RepoCache = @import("repocache.zig").RepoCache;
const namespace = @import("namespace.zig");
const build_profile = @import("build_orchestrator/build_profile.zig");
const build_cache = @import("build_cache.zig");
const cache_solver = @import("build_orchestrator/cache_solver.zig");
const meta = @import("meta.zig");
const path_mod = @import("path.zig");
const namespace_paths = @import("build_orchestrator/namespace_paths.zig");
const split_staging_stage = @import("build_orchestrator/split_staging.zig");
const packaging_stage = @import("build_orchestrator/packaging.zig");
const ui = mere.ui;
const emit = mere.ui.emit;

const NamespaceRunnerFn = *const fn (*mere.Context, namespace.EnvMode, namespace.EnvOptions) anyerror!u8;
const StagePackageFilesFn = *const fn (*mere.Context, package_staging.PackageStagingConfig) anyerror!package_staging.PackageStagingResult;
const CreatePackageArtifactFn = *const fn (*mere.Context, packaging.PackageArtifactConfig) anyerror!packaging.PackageArtifactResult;

const StagedPackage = split_staging_stage.StagedPackage;
const ReportListLimit: usize = 12;
const BuildLogFilename = "build.log";
const BuildReportFilename = "build-report.kdl";

fn defaultCreatePackageArtifact(ctx: *mere.Context, config: packaging.PackageArtifactConfig) !packaging.PackageArtifactResult {
    var packager = packaging.Packager.init(ctx);
    return packager.createPackageArtifact(config);
}

fn computeRecipeHashHex(allocator: std.mem.Allocator, recipe_buf: ?[]const u8) ![]const u8 {
    return hash.calculateBytesHash(allocator, recipe_buf orelse "recipe:unknown");
}

fn envMapToCArray(
    allocator: std.mem.Allocator,
    env_map: *std.process.Environ.Map,
) ![]const [*:0]const u8 {
    const count = env_map.count();
    var result = try allocator.alloc([*:0]const u8, count);
    errdefer allocator.free(result);

    var i: usize = 0;
    var it = env_map.iterator();
    while (it.next()) |entry| {
        const kv_str = try allocator.print("{s}={s}", .{ entry.key_ptr.*, entry.value_ptr.* });
        defer allocator.free(kv_str);
        const kv_z = try allocator.dupeSentinel(u8, kv_str, 0);
        result[i] = kv_z.ptr;
        i += 1;
    }

    return result;
}

fn freeCEnvArray(allocator: std.mem.Allocator, envp: []const [*:0]const u8) void {
    for (envp) |ptr| {
        const slice = std.mem.span(ptr);
        allocator.free(ptr[0 .. slice.len + 1]);
    }
    allocator.free(envp);
}

fn emitBuildStepStart(ctx: *mere.Context, step_name: []const u8, is_last: bool) void {
    emit.stepStartLast(ctx, .build, step_name, is_last);
}

fn emitBuildStepSuccess(ctx: *mere.Context, step_name: []const u8) void {
    emit.stepEnd(ctx, .build, step_name, true);
}

fn emitBuildStepFailure(ctx: *mere.Context, step_name: []const u8) void {
    emit.stepEnd(ctx, .build, step_name, false);
}

fn emitBuildResultDetail(ctx: *mere.Context, label: []const u8, detail: []const u8) void {
    const segments = [_]ui.Segment{
        .{ .text = label, .kind = .normal },
        .{ .text = ": ", .kind = .normal },
        .{ .text = detail, .kind = .detail },
    };
    emit.resultSegments(ctx, .build, &segments);
}

fn emitBuildStatusDetail(
    ctx: *mere.Context,
    severity: ui.Severity,
    subject: []const u8,
    action: []const u8,
    detail: []const u8,
) void {
    const segments = [_]ui.Segment{
        .{ .text = subject, .kind = .normal },
        .{ .text = " ", .kind = .normal },
        .{ .text = action, .kind = .success },
        .{ .text = ": ", .kind = .normal },
        .{ .text = detail, .kind = .detail },
    };
    emit.logSegmentsSeverity(ctx, .build, severity, &segments);
}

fn emitBuildCacheDigest(
    ctx: *mere.Context,
    subject: []const u8,
    restored_from_cache: bool,
    digest_hex: []const u8,
) void {
    emitBuildStatusDetail(
        ctx,
        .info,
        subject,
        if (restored_from_cache) "restored from cache" else "cached",
        digest_hex,
    );
}

fn emitBuildPhaseCacheDigest(
    ctx: *mere.Context,
    phase_name: []const u8,
    restored_from_cache: bool,
    digest_hex: []const u8,
) void {
    const segments = [_]ui.Segment{
        .{ .text = "phase ", .kind = .normal },
        .{ .text = if (restored_from_cache) "restored from cache" else "cached", .kind = .success },
        .{ .text = ": ", .kind = .normal },
        .{ .text = phase_name, .kind = .detail },
        .{ .text = " (", .kind = .detail },
        .{ .text = digest_hex, .kind = .detail },
        .{ .text = ")", .kind = .detail },
    };
    emit.logSegmentsSeverity(ctx, .build, .info, &segments);
}

const SplitConflict = struct {
    path: []const u8,
    first_pkg: usize,
    second_pkg: usize,
};

const SplitStagingReport = struct {
    total_assigned_paths: usize = 0,
    unique_paths: usize = 0,
    conflicts: std.ArrayList(SplitConflict),
    unassigned_paths: std.ArrayList([]const u8),

    fn init() SplitStagingReport {
        return .{
            .conflicts = .empty,
            .unassigned_paths = .empty,
        };
    }

    fn deinit(self: *SplitStagingReport, allocator: std.mem.Allocator) void {
        for (self.conflicts.items) |entry| allocator.free(entry.path);
        self.conflicts.deinit(allocator);
        for (self.unassigned_paths.items) |entry| allocator.free(entry);
        self.unassigned_paths.deinit(allocator);
    }

    fn conflictCount(self: *const SplitStagingReport) usize {
        return self.conflicts.items.len;
    }

    fn unassignedCount(self: *const SplitStagingReport) usize {
        return self.unassigned_paths.items.len;
    }
};

fn collectSplitStagingReport(
    ctx: *mere.Context,
    staged_packages: []const StagedPackage,
    workspace_destdir: []const u8,
) !SplitStagingReport {
    const allocator = ctx.allocator;
    var path_owner = std.StringHashMap(usize).init(allocator);
    defer {
        var it = path_owner.iterator();
        while (it.next()) |entry| {
            allocator.free(entry.key_ptr.*);
        }
        path_owner.deinit();
    }

    var report = SplitStagingReport.init();
    errdefer report.deinit(allocator);

    for (staged_packages) |staged| {
        for (staged.copied_files) |rel_path| {
            report.total_assigned_paths += 1;
            if (path_owner.get(rel_path)) |owner_pkg_idx| {
                if (owner_pkg_idx != staged.pkg_index) {
                    const conflict_path = try allocator.dupe(u8, rel_path);
                    errdefer allocator.free(conflict_path);
                    try report.conflicts.append(allocator, .{
                        .path = conflict_path,
                        .first_pkg = owner_pkg_idx,
                        .second_pkg = staged.pkg_index,
                    });
                }
                continue;
            }

            const key = allocator.dupe(u8, rel_path) catch {
                return ctx.fail(error.OutOfMemory, rel_path, "report: out of memory while tracking assigned files");
            };
            path_owner.put(key, staged.pkg_index) catch {
                allocator.free(key);
                return ctx.fail(error.OutOfMemory, rel_path, "report: out of memory while tracking assigned files");
            };
        }
    }
    const io = path_mod.currentIo();
    var dest_dir = path_mod.openExistingDir(workspace_destdir) catch |err| {
        return ctx.fail(
            if (err == error.OutOfMemory) error.OutOfMemory else error.FileSystem,
            workspace_destdir,
            "report: unable to inspect destdir",
        );
    };
    defer dest_dir.close(io);

    var walker = dest_dir.walk(allocator) catch |err| {
        return ctx.fail(
            if (err == error.OutOfMemory) error.OutOfMemory else error.FileSystem,
            workspace_destdir,
            "report: unable to walk destdir",
        );
    };
    defer walker.deinit();

    while (true) {
        const entry = walker.next(io) catch |err| {
            return ctx.fail(
                if (err == error.OutOfMemory) error.OutOfMemory else error.FileSystem,
                workspace_destdir,
                "report: failed while scanning destdir",
            );
        };
        if (entry == null) break;
        const entry_val = entry.?;
        if (entry_val.kind != .file and entry_val.kind != .sym_link) continue;

        if (!path_owner.contains(entry_val.path)) {
            const owned = try allocator.dupe(u8, entry_val.path);
            errdefer allocator.free(owned);
            try report.unassigned_paths.append(allocator, owned);
        }
    }

    report.unique_paths = path_owner.count();
    return report;
}

fn emitSplitStagingReport(
    ctx: *mere.Context,
    parsed_recipe: *const recipe.Recipe,
    report: *const SplitStagingReport,
) void {
    const allocator = ctx.allocator;
    const conflict_count = report.conflictCount();
    const unassigned_count = report.unassignedCount();

    const assigned_text = allocator.print("{d}", .{report.total_assigned_paths}) catch {
        emit.logLineSeverity(ctx, .build, .warn, "report: out of memory while formatting split summary");
        return;
    };
    defer allocator.free(assigned_text);
    const unique_text = allocator.print("{d}", .{report.unique_paths}) catch {
        emit.logLineSeverity(ctx, .build, .warn, "report: out of memory while formatting split summary");
        return;
    };
    defer allocator.free(unique_text);
    const conflicts_text = allocator.print("{d}", .{conflict_count}) catch {
        emit.logLineSeverity(ctx, .build, .warn, "report: out of memory while formatting split summary");
        return;
    };
    defer allocator.free(conflicts_text);
    const unassigned_text = allocator.print("{d}", .{unassigned_count}) catch {
        emit.logLineSeverity(ctx, .build, .warn, "report: out of memory while formatting split summary");
        return;
    };
    defer allocator.free(unassigned_text);

    const conflict_kind: ui.SegmentKind = if (conflict_count > 0) .warn else .detail;
    const unassigned_kind: ui.SegmentKind = if (unassigned_count > 0) .warn else .detail;
    const summary_segments = [_]ui.Segment{
        .{ .text = "split report: assigned=", .kind = .normal },
        .{ .text = assigned_text, .kind = .detail },
        .{ .text = " unique=", .kind = .normal },
        .{ .text = unique_text, .kind = .detail },
        .{ .text = " conflicts=", .kind = .normal },
        .{ .text = conflicts_text, .kind = conflict_kind },
        .{ .text = " unassigned=", .kind = .normal },
        .{ .text = unassigned_text, .kind = unassigned_kind },
    };
    const summary_severity: ui.Severity = if (conflict_count > 0 or unassigned_count > 0) .warn else .info;
    emit.logSegmentsSeverity(ctx, .build, summary_severity, &summary_segments);

    if (conflict_count > 0) {
        var si: usize = 0;
        const conflict_limit = @min(conflict_count, ReportListLimit);
        while (si < conflict_limit) : (si += 1) {
            const sample = report.conflicts.items[si];
            const first_pkg = parsed_recipe.packages.items[sample.first_pkg].name;
            const second_pkg = parsed_recipe.packages.items[sample.second_pkg].name;
            const conflict_segments = [_]ui.Segment{
                .{ .text = "  conflict:", .kind = .warn },
                .{ .text = " ", .kind = .normal },
                .{ .text = sample.path, .kind = .detail },
                .{ .text = " in ", .kind = .normal },
                .{ .text = first_pkg, .kind = .normal },
                .{ .text = " and ", .kind = .normal },
                .{ .text = second_pkg, .kind = .normal },
            };
            emit.logSegmentsSeverity(ctx, .build, .warn, &conflict_segments);
        }
        if (conflict_count > conflict_limit) {
            const more_conflicts = allocator.print("{d}", .{conflict_count - conflict_limit}) catch {
                emit.logLineSeverity(ctx, .build, .warn, "report: out of memory while formatting conflict summary");
                return;
            };
            defer allocator.free(more_conflicts);
            const more_segments = [_]ui.Segment{
                .{ .text = "  conflict", .kind = .warn },
                .{ .text = " ... +", .kind = .normal },
                .{ .text = more_conflicts, .kind = .detail },
                .{ .text = " more", .kind = .normal },
            };
            emit.logSegmentsSeverity(ctx, .build, .warn, &more_segments);
        }
    }

    if (unassigned_count > 0) {
        const unassigned_limit = @min(unassigned_count, ReportListLimit);
        var ui_idx: usize = 0;
        while (ui_idx < unassigned_limit) : (ui_idx += 1) {
            const path_unassigned = report.unassigned_paths.items[ui_idx];
            const unassigned_segments = [_]ui.Segment{
                .{ .text = "  unassigned:", .kind = .warn },
                .{ .text = " ", .kind = .normal },
                .{ .text = path_unassigned, .kind = .detail },
            };
            emit.logSegmentsSeverity(ctx, .build, .warn, &unassigned_segments);
        }
        if (unassigned_count > unassigned_limit) {
            const more_unassigned = allocator.print("{d}", .{unassigned_count - unassigned_limit}) catch {
                emit.logLineSeverity(ctx, .build, .warn, "report: out of memory while formatting unassigned summary");
                return;
            };
            defer allocator.free(more_unassigned);
            const more_segments = [_]ui.Segment{
                .{ .text = "  unassigned", .kind = .warn },
                .{ .text = " ... +", .kind = .normal },
                .{ .text = more_unassigned, .kind = .detail },
                .{ .text = " more", .kind = .normal },
            };
            emit.logSegmentsSeverity(ctx, .build, .warn, &more_segments);
        }
    }
}

fn buildLogPath(allocator: std.mem.Allocator, recipe_root: []const u8) error{OutOfMemory}![]const u8 {
    return std.fs.path.join(allocator, &.{ recipe_root, BuildLogFilename });
}

fn buildReportPath(allocator: std.mem.Allocator, recipe_root: []const u8) error{OutOfMemory}![]const u8 {
    return std.fs.path.join(allocator, &.{ recipe_root, BuildReportFilename });
}

fn writeKdlQuotedString(writer: anytype, raw: []const u8) !void {
    try writer.writeByte('"');
    for (raw) |ch| {
        switch (ch) {
            '"' => try writer.writeAll("\\\""),
            '\\' => try writer.writeAll("\\\\"),
            '\n' => try writer.writeAll("\\n"),
            '\r' => try writer.writeAll("\\r"),
            '\t' => try writer.writeAll("\\t"),
            else => {
                if (ch < 0x20) {
                    try writer.print("\\u{{{x:0>2}}}", .{ch});
                } else {
                    try writer.writeByte(ch);
                }
            },
        }
    }
    try writer.writeByte('"');
}

fn writeBuildReport(
    allocator: std.mem.Allocator,
    parsed_recipe: *const recipe.Recipe,
    workspace: *const workspace_manager.Workspace,
    report: *const SplitStagingReport,
) !void {
    const report_path = try buildReportPath(allocator, workspace.recipe_root);
    defer allocator.free(report_path);

    var content: std.ArrayList(u8) = .empty;
    defer content.deinit(allocator);
    var out_buf: std.Io.Writer.Allocating = .fromArrayList(allocator, &content);
    const out = &out_buf.writer;

    try out.writeAll("build-report {\n");
    try out.writeAll("  recipe ");
    try writeKdlQuotedString(out, parsed_recipe.name);
    try out.writeByte('\n');
    try out.writeAll("  version ");
    try writeKdlQuotedString(out, parsed_recipe.version);
    try out.writeByte('\n');
    try out.print("  release {d}\n", .{parsed_recipe.release});
    try out.writeAll("  arch ");
    try writeKdlQuotedString(out, parsed_recipe.arch orelse "unknown");
    try out.writeByte('\n');
    try out.writeAll("  workspace ");
    try writeKdlQuotedString(out, workspace.recipe_root);
    try out.writeByte('\n');
    try out.writeAll("}\n\n");

    try out.print(
        "split-staging assigned={d} unique={d} conflicts={d} unassigned={d}\n",
        .{
            report.total_assigned_paths,
            report.unique_paths,
            report.conflictCount(),
            report.unassignedCount(),
        },
    );

    for (report.conflicts.items) |entry| {
        try out.writeAll("conflict ");
        try out.writeAll("path=");
        try writeKdlQuotedString(out, entry.path);
        try out.writeAll(" first-package=");
        try writeKdlQuotedString(out, parsed_recipe.packages.items[entry.first_pkg].name);
        try out.writeAll(" second-package=");
        try writeKdlQuotedString(out, parsed_recipe.packages.items[entry.second_pkg].name);
        try out.writeByte('\n');
    }

    for (report.unassigned_paths.items) |entry| {
        try out.writeAll("unassigned ");
        try writeKdlQuotedString(out, entry);
        try out.writeByte('\n');
    }

    try path_mod.ensureParent(report_path);
    const file = try std.Io.Dir.createFileAbsolute(path_mod.currentIo(), report_path, .{ .truncate = true });
    defer file.close(path_mod.currentIo());
    content = out_buf.toArrayList();
    try file.writeStreamingAll(path_mod.currentIo(), content.items);
}

fn emitFinalBuildArtifactPaths(
    ctx: *mere.Context,
    workspace: *const workspace_manager.Workspace,
) error{OutOfMemory}!void {
    const allocator = ctx.allocator;
    emitBuildResultDetail(ctx, "workspace", workspace.recipe_root);

    const log_path = try buildLogPath(allocator, workspace.recipe_root);
    defer allocator.free(log_path);
    emitBuildResultFile(ctx, "build log", log_path);

    const report_path = try buildReportPath(allocator, workspace.recipe_root);
    defer allocator.free(report_path);
    emitBuildResultFile(ctx, "build report", report_path);
}

/// Name a file the build may have written, if it is there.
fn emitBuildResultFile(ctx: *mere.Context, label: []const u8, file_path: []const u8) void {
    std.Io.Dir.accessAbsolute(path_mod.currentIo(), file_path, .{}) catch |err| {
        if (err != error.FileNotFound) ctx.debug("cannot look for the {s} {s}: {s}", .{ label, file_path, @errorName(err) });
        return;
    };
    emitBuildResultDetail(ctx, label, file_path);
}

/// BuildExecutionState centralizes the mutable context required to execute a build.
/// Phase-specific helpers will progressively populate these fields so that resource
/// ownership and teardown can be handled in one place.
pub const BuildExecutionState = struct {
    ctx: *mere.Context,
    allocator: std.mem.Allocator,
    recipe_buf: ?[]const u8,
    recipe_dir: []const u8,
    download_client: ?download.TransferClient,
    cache: bool,
    /// Deny network access to the build phases of recipes that do not set needs-network.
    no_network: bool,
    cache_dir: ?[]const u8,
    progress_cb: ?*ProgressCallback,
    failure_policy: FailurePolicy,
    progress_recorder: ProgressRecorder,

    // Scratch fields that later helpers will populate.
    parsed_recipe: ?*recipe.Recipe,
    src_working_dir: ?[]const u8,
    src_working_dir_buffer: ?[]u8,
    host_env: ?std.process.Environ.Map,
    pkg_install_dir: ?[]u8,
    build_profile_instance: ?build_profile.BuildProfile,
    namespace_runner: NamespaceRunnerFn,
    recipe_loaded: bool,
    execution: cache_solver.ExecutionTrace,
    staged_packages: std.ArrayList(StagedPackage),
    split_staging_errors_encountered: bool,
    stage_package_files_fn: StagePackageFilesFn,
    packaging_errors_encountered: bool,
    packaged_archives: std.ArrayList([]const u8),
    create_package_artifact_fn: CreatePackageArtifactFn,

    pub fn init(allocator: std.mem.Allocator, ctx: *mere.Context, request: BuildRequest) BuildExecutionState {
        return BuildExecutionState{
            .ctx = ctx,
            .allocator = allocator,
            .recipe_buf = request.recipe_text,
            .recipe_dir = request.recipe_dir,
            .download_client = request.download_client,
            .cache = request.cache,
            .no_network = request.no_network,
            .cache_dir = request.cache_dir,
            .progress_cb = request.progress_callback,
            .failure_policy = request.failure_policy,
            .progress_recorder = .{ .completed_steps = 0 },
            .parsed_recipe = null,
            .src_working_dir = null,
            .src_working_dir_buffer = null,
            .host_env = null,
            .pkg_install_dir = null,
            .build_profile_instance = null,
            .namespace_runner = &namespace.forkAndEnterEnv,
            .recipe_loaded = false,
            .execution = .{},
            .staged_packages = .empty,
            .split_staging_errors_encountered = false,
            .stage_package_files_fn = &package_staging.stagePackageFiles,
            .packaging_errors_encountered = false,
            .packaged_archives = .empty,
            .create_package_artifact_fn = &defaultCreatePackageArtifact,
        };
    }

    pub fn deinit(self: *BuildExecutionState) void {
        if (self.src_working_dir_buffer) |buf| {
            self.allocator.free(buf);
            self.src_working_dir_buffer = null;
        }
        if (self.host_env) |*env| {
            env.deinit();
            self.host_env = null;
        }
        if (self.pkg_install_dir) |dir| {
            self.allocator.free(dir);
            self.pkg_install_dir = null;
        }
        if (self.build_profile_instance) |*profile| {
            // Note: cleanup() or preserve() should have been called before deinit
            // This is a safety fallback
            profile.cleanup();
            self.build_profile_instance = null;
        }
        self.execution.deinit();
        var ci: usize = 0;
        while (ci < self.staged_packages.items.len) : (ci += 1) self.staged_packages.items[ci].deinit(self.allocator);
        self.staged_packages.deinit(self.allocator);
        var pi: usize = 0;
        while (pi < self.packaged_archives.items.len) : (pi += 1) {
            self.allocator.free(self.packaged_archives.items[pi]);
        }
        self.packaged_archives.deinit(self.allocator);
        self.src_working_dir = null;
        self.recipe_loaded = false;
        self.parsed_recipe = null;
    }

    pub fn resetPackagedArchives(self: *BuildExecutionState) void {
        var i: usize = 0;
        while (i < self.packaged_archives.items.len) : (i += 1) {
            self.allocator.free(self.packaged_archives.items[i]);
        }
        self.packaged_archives.clearRetainingCapacity();
    }

    pub fn takePackagedArchives(self: *BuildExecutionState) std.ArrayList([]const u8) {
        const taken = self.packaged_archives;
        self.packaged_archives = .empty;
        return taken;
    }
};
pub const BuildStatus = enum {
    success,
    partial_failure,
    failure,
};

pub const FailurePolicy = enum {
    StopOnError,
    ContinueOnError,
};

/// Build orchestration error set
///
/// Standard Errors:
/// - OutOfMemory: Memory allocation failed during build operations
/// - FileSystem: File operations failed (workspace creation, artifact handling, archive creation, etc.)
/// - PermissionDenied: Insufficient permissions for build operations
/// - InvalidInput: Invalid build configuration or recipe data
/// - Network: Network operations failed during source download or dependency installation
///
/// Build-Specific Errors:
/// - WorkspaceCreationFailed: Failed to create or set up build workspace
/// - DependencyInstallFailed: Failed to install one or more recipe dependencies
/// - SourceDownloadFailed: Failed to download recipe sources
/// - PhaseExecutionFailed: Build phase (prepare/build/check/install) failed
/// - SplitStagingFailed: Failed to stage one or more split packages
/// - PackageCreationFailed: Failed to create package archive
const Std = errors.StandardErrors;
pub const BuildError = Std.OutOfMemory || Std.FileSystem || Std.PermissionDenied || Std.InvalidInput || Std.Network || error{
    WorkspaceCreationFailed,
    DependencyInstallFailed,
    SourceDownloadFailed,
    PhaseExecutionFailed,
    SplitStagingFailed,
    PackageCreationFailed,
};

pub const BuildResult = struct {
    status: BuildStatus,
    packages_created: std.ArrayList([]const u8),
    allocator: std.mem.Allocator,

    pub fn deinit(self: *BuildResult) void {
        // Free each duplicated archive path owned by the result, then deinit the list.
        for (self.packages_created.items[0..self.packages_created.items.len]) |p| {
            self.allocator.free(p);
        }
        self.packages_created.deinit(self.allocator);
        // Defensive note: BuildResult.allocator is not freed here. The allocator's lifetime
        // is managed by the caller/context that provided it.
    }
};

pub const ProgressRecorder = struct {
    completed_steps: usize,
};

pub const ProgressCallback = struct {
    on_step: ?*const fn (*ProgressRecorder) void,
    userdata: ?*ProgressRecorder,
};

pub const BuildRequest = struct {
    recipe_text: ?[]const u8 = null,
    recipe_dir: []const u8,
    download_client: ?download.TransferClient = null,
    cache: bool = true,
    no_network: bool = false,
    cache_dir: ?[]const u8,
    progress_callback: ?*ProgressCallback = null,
    failure_policy: FailurePolicy = FailurePolicy.StopOnError,
    pub fn init() BuildRequest {
        return .{
            .recipe_text = null,
            .recipe_dir = "",
            .download_client = null,
            .cache = true,
            .no_network = false,
            .cache_dir = null,
            .progress_callback = null,
            .failure_policy = FailurePolicy.StopOnError,
        };
    }
};

pub fn planBuild(ctx: *mere.Context, request: BuildRequest) !BuildPlan {
    const allocator = ctx.allocator;

    var state = BuildExecutionState.init(allocator, ctx, request);
    errdefer state.deinit();

    var r = try loadRecipe(&state);
    errdefer r.deinit();
    state.recipe_loaded = true;

    emit.phaseStart(state.ctx, .prepare, recipeSubject(&r));

    var workspace_stage = try createWorkspace(&state, &r);
    errdefer workspace_stage.deinit();
    const workspace = workspace_stage.workspace;

    emit.stepStartLast(state.ctx, .prepare, "fetch sources", false);
    restoreOrFetchSources(&state, &r, &workspace) catch |err| {
        emit.stepEnd(state.ctx, .prepare, "fetch sources", false);
        emit.phaseEnd(state.ctx, .prepare, false);
        return err;
    };
    emit.stepEnd(state.ctx, .prepare, "fetch sources", true);

    emit.stepStartLast(state.ctx, .prepare, "unpack", true);
    restoreOrUnpackSources(&state, &r, &workspace) catch |err| {
        emit.stepEnd(state.ctx, .prepare, "unpack", false);
        emit.phaseEnd(state.ctx, .prepare, false);
        return err;
    };
    emit.stepEnd(state.ctx, .prepare, "unpack", true);
    emit.phaseEnd(state.ctx, .prepare, true);

    _ = try prepareEnvironment(&state, &r, &workspace);

    return BuildPlan{
        .state = state,
        .parsed_recipe = r,
        .workspace_stage = workspace_stage,
    };
}

pub fn executeBuild(ctx: *mere.Context, request: BuildRequest) !BuildResult {
    var build_plan = try planBuild(ctx, request);
    defer build_plan.deinit();
    return build_plan.execute();
}

pub const BuildPlan = struct {
    state: BuildExecutionState,
    parsed_recipe: recipe.Recipe,
    workspace_stage: WorkspaceStage,

    pub fn deinit(self: *BuildPlan) void {
        self.workspace_stage.deinit();
        self.parsed_recipe.deinit();
        self.state.deinit();
    }

    pub fn execute(self: *BuildPlan) !BuildResult {
        const workspace = self.workspace_stage.workspace;
        errdefer appendBuildProfileDiagnostic(&self.state, workspace.profile_dir);

        const host_env = if (self.state.host_env) |*env| env else {
            self.state.ctx.setDiagnosticContext("host_env", "missing build environment");
            return BuildError.InvalidInput;
        };

        emit.phaseStart(self.state.ctx, .build, recipeSubject(&self.parsed_recipe));

        try self.runProfileStage(&workspace);
        try self.runDependenciesStage();
        try self.runRecipeExecutionStage(&workspace, host_env);
        try self.runPackagingStage(&workspace);
        return self.runFinalizeStage(&workspace);
    }

    fn runProfileStage(self: *BuildPlan, workspace: *const workspace_manager.Workspace) !void {
        emitBuildStepStart(self.state.ctx, "create profile", false);
        createBuildProfile(&self.state, workspace) catch |err| {
            emitBuildStepFailure(self.state.ctx, "create profile");
            return err;
        };
        emitBuildStepSuccess(self.state.ctx, "create profile");
    }

    fn runDependenciesStage(self: *BuildPlan) !void {
        emitBuildStepStart(self.state.ctx, "install dependencies", false);
        installDependencies(&self.state, &self.parsed_recipe) catch |err| {
            emitBuildStepFailure(self.state.ctx, "install dependencies");
            return err;
        };
        emitBuildStepSuccess(self.state.ctx, "install dependencies");
    }

    fn runRecipeExecutionStage(
        self: *BuildPlan,
        workspace: *const workspace_manager.Workspace,
        host_env: *std.process.Environ.Map,
    ) !void {
        emitBuildStepStart(self.state.ctx, "recipe execution", false);
        executePhases(&self.state, &self.parsed_recipe, host_env, workspace) catch |err| {
            emitBuildStepFailure(self.state.ctx, "recipe execution");
            return err;
        };
        emitBuildStepSuccess(self.state.ctx, "recipe execution");
    }

    fn runPackagingStage(self: *BuildPlan, workspace: *const workspace_manager.Workspace) !void {
        emitBuildStepStart(self.state.ctx, "stage packages", false);
        restoreOrStageSplitPackages(
            &self.state,
            &self.parsed_recipe,
            workspace,
        ) catch |err| {
            emitBuildStepFailure(self.state.ctx, "stage packages");
            return err;
        };
        emitBuildStepSuccess(self.state.ctx, "stage packages");
        emitBuildStepStart(self.state.ctx, "package artifacts", false);
        self.state.resetPackagedArchives();
        self.state.packaging_errors_encountered = false;
        const package_archive_recorder = packaging_stage.PackageArchiveNodeRecorder{
            .ptr = @ptrCast(&self.state),
            .record_fn = &recordPackageArchiveNode,
        };
        packaging_stage.packageArtifacts(
            self.state.allocator,
            self.state.ctx,
            self.state.failure_policy == FailurePolicy.StopOnError,
            self.state.cache,
            self.state.create_package_artifact_fn,
            &self.parsed_recipe,
            self.state.staged_packages.items,
            &self.state.packaged_archives,
            &self.state.packaging_errors_encountered,
            emitPackageMetadataReport,
            package_archive_recorder,
        ) catch |err| {
            emitBuildStepFailure(self.state.ctx, "package artifacts");
            return err;
        };
        var split_report = collectSplitStagingReport(
            self.state.ctx,
            self.state.staged_packages.items,
            workspace.destdir,
        ) catch |err| {
            self.state.ctx.debug("failed to collect split staging report: {s}", .{@errorName(err)});
            emit.logFmtSeverity(
                self.state.ctx,
                .build,
                .warn,
                "report: unable to collect split staging report ({s})",
                .{@errorName(err)},
            );
            emitBuildStepSuccess(self.state.ctx, "package artifacts");
            return;
        };
        defer split_report.deinit(self.state.allocator);

        emitSplitStagingReport(self.state.ctx, &self.parsed_recipe, &split_report);
        writeBuildReport(
            self.state.allocator,
            &self.parsed_recipe,
            workspace,
            &split_report,
        ) catch |err| {
            self.state.ctx.debug("failed to write build report: {s}", .{@errorName(err)});
            emit.logFmtSeverity(
                self.state.ctx,
                .build,
                .warn,
                "report: unable to write build report ({s})",
                .{@errorName(err)},
            );
        };
        emitBuildStepSuccess(self.state.ctx, "package artifacts");
    }

    fn runFinalizeStage(self: *BuildPlan, workspace: *const workspace_manager.Workspace) !BuildResult {
        emitBuildStepStart(self.state.ctx, "finalize", true);

        const result = finalizeResult(&self.state, workspace, &self.parsed_recipe) catch |err| {
            emitBuildStepFailure(self.state.ctx, "finalize");
            return err;
        };
        emit.stepEnd(self.state.ctx, .build, "finalize", true);
        emit.phaseEnd(self.state.ctx, .build, true);

        if (self.state.build_profile_instance) |*profile| {
            if (result.status == .success) {
                self.state.allocator.free(profile.profile_path);
            } else {
                profile.cleanup();
            }
            self.state.build_profile_instance = null;
        }

        return result;
    }
};

fn restoreOrStageSplitPackages(
    state: *BuildExecutionState,
    parsed_recipe: *const recipe.Recipe,
    workspace: *const workspace_manager.Workspace,
) BuildError!void {
    var restored = cache_solver.restore(
        state.allocator,
        state.ctx,
        cache_solver.restoreSplitStageRequest(
            state.cache,
            parsed_recipe,
            workspace.destdir,
            workspace.recipe_root,
            &state.staged_packages,
        ),
    ) catch |err| {
        return mapBuildCacheError(state.ctx, workspace.recipe_root, "failed to restore split-stage cache", err);
    };
    if (restored) |*result| {
        defer result.deinit();
        const hit = result.node;
        state.split_staging_errors_encountered = false;
        try recordNodeResult(state, .split_stage, .restored_from_cache, .split_tree, hit.key_hex, hit.digest_hex, null);
        emitBuildCacheDigest(state.ctx, "split staging", true, hit.digest_hex);
        return;
    }

    split_staging_stage.stageSplitPackages(
        state.allocator,
        state.ctx,
        state.failure_policy == FailurePolicy.StopOnError,
        state.stage_package_files_fn,
        parsed_recipe.name,
        parsed_recipe.packages.items,
        workspace.recipe_root,
        workspace.destdir,
        &state.staged_packages,
        &state.split_staging_errors_encountered,
    ) catch |err| {
        return err;
    };

    // Under FailurePolicy.ContinueOnError, stageSplitPackages can skip a
    // sub-package that failed to stage and still return successfully.
    // Caching that result would let a later rebuild restore the same
    // incomplete package set from cache while reporting success.
    if (state.split_staging_errors_encountered) return;

    var stored = cache_solver.persist(
        state.allocator,
        state.ctx,
        cache_solver.persistSplitStageRequest(
            parsed_recipe,
            workspace.destdir,
            workspace.recipe_root,
            state.staged_packages.items,
        ),
    ) catch |err| {
        return mapBuildCacheError(state.ctx, workspace.recipe_root, "failed to persist split-stage cache", err);
    };
    defer stored.deinit();
    try recordNodeResult(state, .split_stage, .executed, .split_tree, stored.key_hex, stored.digest_hex, null);
    emitBuildCacheDigest(state.ctx, "split staging", false, stored.digest_hex);
}

fn appendBuildProfileDiagnostic(state: *const BuildExecutionState, workspace_profile_dir: []const u8) void {
    const ctx = state.ctx;
    const diag = ctx.getDiagnosticContext();
    const details = diag.details orelse "";
    if (std.mem.indexOf(u8, details, "build_profile=") != null) return;

    const profile = if (state.build_profile_instance) |*p| p.profile_path else "<none>";
    const subject = diag.subject orelse workspace_profile_dir;
    if (details.len == 0) {
        ctx.setDiagnosticContextFmt(subject, "build_profile={s}", .{profile});
    } else {
        ctx.setDiagnosticContextFmt(subject, "{s}; build_profile={s}", .{ details, profile });
    }
}

const WorkspaceStage = struct {
    manager: workspace_manager.WorkspaceManager,
    workspace: workspace_manager.Workspace,

    pub fn deinit(self: *WorkspaceStage) void {
        _ = self.manager;
        self.workspace.deinit();
    }
};

fn createWorkspace(state: *BuildExecutionState, parsed_recipe: *const recipe.Recipe) BuildError!WorkspaceStage {
    const ctx = state.ctx;

    // Use setDiagnosticContext to copy recipe name to arena since recipe may be freed before CLI reads context
    ctx.setDiagnosticContext(parsed_recipe.name, null);

    var manager = workspace_manager.WorkspaceManager.init(ctx);
    const workspace = manager.createWorkspace(parsed_recipe) catch |err| {
        return switch (err) {
            error.OutOfMemory => ctx.fail(BuildError.OutOfMemory, parsed_recipe.name, "failed to create workspace"),
            else => ctx.remapOrFail(err, BuildError.WorkspaceCreationFailed, parsed_recipe.name, "failed to create workspace"),
        };
    };

    state.src_working_dir = workspace.src_dir;

    return WorkspaceStage{
        .manager = manager,
        .workspace = workspace,
    };
}

/// Create a build profile for isolated dependency installation.
fn createBuildProfile(state: *BuildExecutionState, workspace: *const workspace_manager.Workspace) BuildError!void {
    const ctx = state.ctx;

    ctx.debug("creating isolated build profile", .{});

    const profile = build_profile.BuildProfile.create(ctx, workspace.profile_dir) catch |err| {
        ctx.setDiagnosticContext("build_profile", "failed to create build profile");
        return switch (err) {
            error.OutOfMemory => BuildError.OutOfMemory,
            error.PermissionDenied => BuildError.PermissionDenied,
            else => BuildError.WorkspaceCreationFailed,
        };
    };

    state.build_profile_instance = profile;
    const segments = [_]ui.Segment{
        .{ .text = "profile ", .kind = .normal },
        .{ .text = "created", .kind = .success },
        .{ .text = ": ", .kind = .normal },
        .{ .text = profile.profile_path, .kind = .detail },
    };
    emit.logSegmentsSeverity(ctx, .build, .info, &segments);
}

fn downloadSources(state: *BuildExecutionState, parsed_recipe: *const recipe.Recipe, workspace: *const workspace_manager.Workspace) BuildError!void {
    const ctx = state.ctx;

    try stageRecipeCompanionFiles(state, workspace);

    if (parsed_recipe.sources.items.len == 0) {
        return;
    }

    const client = state.download_client orelse {
        return ctx.fail(BuildError.InvalidInput, "download_client", "missing download client");
    };

    const cfg = source_manager.DownloadConfig{
        .sources = parsed_recipe.sources.items,
        .client = client,
        .cache_dir = state.cache_dir,
        .workspace_sources_dir = workspace.sources_dir,
        .recipe_dir = state.recipe_dir,
        .recipe = parsed_recipe,
    };

    var result = source_manager.download(ctx, cfg) catch |err| {
        // Preserve detailed diagnostics from lower layers (URL/hash mismatch).
        // Only provide a fallback when no details are present.
        const diag = ctx.getDiagnosticContext();
        if (diag.details == null) {
            ctx.setDiagnosticContextFmt(diag.subject orelse cfg.recipe_dir, "failed to download sources: {s}", .{@errorName(err)});
        }
        return switch (err) {
            error.OutOfMemory => BuildError.OutOfMemory,
            else => BuildError.SourceDownloadFailed,
        };
    };
    defer result.deinit(ctx.allocator);
}

fn stageRecipeCompanionFiles(state: *BuildExecutionState, workspace: *const workspace_manager.Workspace) BuildError!void {
    const ctx = state.ctx;

    // Some tests construct recipes from in-memory text and intentionally leave recipe_dir empty.
    if (state.recipe_dir.len == 0) return;

    var recipe_dir = path_mod.openExistingDir(state.recipe_dir) catch |err| {
        ctx.setDiagnosticContext(state.recipe_dir, "failed to open recipe directory");
        return switch (err) {
            error.AccessDenied => BuildError.PermissionDenied,
            else => BuildError.FileSystem,
        };
    };
    defer recipe_dir.close(path_mod.currentIo());

    var it = recipe_dir.iterate();
    while (true) {
        const entry = it.next(path_mod.currentIo()) catch |iter_err| {
            ctx.setDiagnosticContext(state.recipe_dir, "failed to iterate recipe directory");
            return switch (iter_err) {
                error.AccessDenied => BuildError.PermissionDenied,
                else => BuildError.FileSystem,
            };
        } orelse break;

        switch (entry.kind) {
            .file, .sym_link => {},
            else => continue,
        }

        if (std.mem.eql(u8, entry.name, "recipe.kdl")) continue;

        const src_path = std.fs.path.join(state.allocator, &.{ state.recipe_dir, entry.name }) catch {
            return ctx.fail(BuildError.OutOfMemory, state.recipe_dir, "failed to allocate companion source path");
        };
        defer state.allocator.free(src_path);

        const dest_path = std.fs.path.join(state.allocator, &.{ workspace.sources_dir, entry.name }) catch {
            return ctx.fail(BuildError.OutOfMemory, workspace.sources_dir, "failed to allocate workspace source path");
        };
        defer state.allocator.free(dest_path);

        var dest_exists = true;
        std.Io.Dir.accessAbsolute(path_mod.currentIo(), dest_path, .{}) catch |access_err| switch (access_err) {
            error.FileNotFound => dest_exists = false,
            error.AccessDenied => return ctx.fail(BuildError.PermissionDenied, dest_path, "cannot access workspace source path"),
            else => return ctx.fail(BuildError.FileSystem, dest_path, "failed to check existing workspace source"),
        };
        if (dest_exists) {
            ctx.debug("companion source already staged: {s}", .{dest_path});
            continue;
        }

        path_mod.copyFile(src_path, dest_path) catch |copy_err| {
            return switch (copy_err) {
                error.AccessDenied => ctx.fail(BuildError.PermissionDenied, src_path, "failed to stage companion source"),
                else => ctx.fail(BuildError.FileSystem, src_path, "failed to stage companion source"),
            };
        };

        ctx.debug("staged companion source: {s} -> {s}", .{ src_path, dest_path });
    }
}

fn restoreOrFetchSources(state: *BuildExecutionState, parsed_recipe: *const recipe.Recipe, workspace: *const workspace_manager.Workspace) BuildError!void {
    const Miss = struct {
        state: *BuildExecutionState,
        parsed_recipe: *const recipe.Recipe,
        workspace: *const workspace_manager.Workspace,

        fn run(ptr: *anyopaque) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            try downloadSources(self.state, self.parsed_recipe, self.workspace);
        }
    };
    const miss = Miss{
        .state = state,
        .parsed_recipe = parsed_recipe,
        .workspace = workspace,
    };

    var solved = cache_solver.solveSourceFetch(
        .{
            .allocator = state.allocator,
            .ctx = state.ctx,
            .cache = state.cache,
        },
        .{
            .recipe_dir = state.recipe_dir,
            .parsed_recipe = parsed_recipe,
            .workspace_sources_dir = workspace.sources_dir,
        },
        .{ .ptr = @constCast(&miss), .run_fn = Miss.run },
    ) catch |err| {
        return switch (err) {
            error.OutOfMemory => BuildError.OutOfMemory,
            error.PermissionDenied => BuildError.PermissionDenied,
            error.InvalidInput => BuildError.InvalidInput,
            error.FileSystem => BuildError.FileSystem,
            error.SourceDownloadFailed => BuildError.SourceDownloadFailed,
            else => state.ctx.fail(BuildError.FileSystem, workspace.sources_dir, "failed to solve source fetch"),
        };
    };
    defer solved.deinit();
    try recordNodeResult(state, .source_fetch, solved.execution, .source_fetch, solved.output.key_hex, solved.output.digest_hex, solved.output.actual_subpath);
    if (solved.execution == .restored_from_cache) {
        const segments = [_]ui.Segment{
            .{ .text = "sources ", .kind = .normal },
            .{ .text = "restored from cache", .kind = .success },
            .{ .text = ": ", .kind = .normal },
            .{ .text = solved.output.digest_hex, .kind = .detail },
        };
        emit.logSegmentsSeverity(state.ctx, .prepare, .info, &segments);
    } else {
        const segments = [_]ui.Segment{
            .{ .text = "sources ", .kind = .normal },
            .{ .text = "cached", .kind = .success },
            .{ .text = ": ", .kind = .normal },
            .{ .text = solved.output.digest_hex, .kind = .detail },
        };
        emit.logSegmentsSeverity(state.ctx, .prepare, .info, &segments);
    }
}

fn unpackSources(state: *BuildExecutionState, parsed_recipe: *const recipe.Recipe, workspace: *const workspace_manager.Workspace) BuildError!void {
    if (parsed_recipe.sources.items.len == 0) {
        return;
    }

    const ctx = state.ctx;
    const allocator = state.allocator;

    var unpack_res = source_unpacker.unpackFirstSource(allocator, ctx, workspace.sources_dir, workspace.src_dir, parsed_recipe) catch |err| {
        if (err == source_unpacker.UnpackError.NoSources) {
            return;
        }
        if (ctx.diagnostic_context == null) {
            ctx.setDiagnosticContext(workspace.src_dir, "failed to unpack first source");
        }
        return switch (err) {
            error.OutOfMemory => BuildError.OutOfMemory,
            error.PermissionDenied => BuildError.PermissionDenied,
            else => BuildError.FileSystem,
        };
    };
    defer unpack_res.deinit(allocator);

    const dup = allocator.dupe(u8, unpack_res.actual_src_dir) catch {
        return ctx.fail(BuildError.OutOfMemory, unpack_res.actual_src_dir, "failed to copy source dir");
    };

    if (state.src_working_dir_buffer) |buf| {
        allocator.free(buf);
    }

    state.src_working_dir = dup;
    state.src_working_dir_buffer = dup;

    const segments = [_]ui.Segment{
        .{ .text = "source dir ", .kind = .normal },
        .{ .text = "unpacked", .kind = .success },
        .{ .text = ": ", .kind = .normal },
        .{ .text = dup, .kind = .detail },
    };
    emit.logSegmentsSeverity(ctx, .prepare, .info, &segments);
}

fn restoreOrUnpackSources(state: *BuildExecutionState, parsed_recipe: *const recipe.Recipe, workspace: *const workspace_manager.Workspace) BuildError!void {
    if (parsed_recipe.sources.items.len == 0) return;
    const Miss = struct {
        state: *BuildExecutionState,
        parsed_recipe: *const recipe.Recipe,
        workspace: *const workspace_manager.Workspace,

        fn run(ptr: *anyopaque) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            try unpackSources(self.state, self.parsed_recipe, self.workspace);
        }
    };
    const miss = Miss{
        .state = state,
        .parsed_recipe = parsed_recipe,
        .workspace = workspace,
    };

    var solved = cache_solver.solveSourceUnpack(
        .{
            .allocator = state.allocator,
            .ctx = state.ctx,
            .cache = state.cache,
        },
        .{
            .recipe_dir = state.recipe_dir,
            .parsed_recipe = parsed_recipe,
            .workspace_sources_dir = workspace.sources_dir,
            .workspace_src_dir = workspace.src_dir,
            .actual_src_dir = &state.src_working_dir,
        },
        .{ .ptr = @constCast(&miss), .run_fn = Miss.run },
    ) catch |err| {
        return switch (err) {
            error.OutOfMemory => BuildError.OutOfMemory,
            error.PermissionDenied => BuildError.PermissionDenied,
            error.InvalidInput => BuildError.InvalidInput,
            error.FileSystem => BuildError.FileSystem,
            else => state.ctx.fail(BuildError.FileSystem, workspace.src_dir, "failed to solve source unpack"),
        };
    };
    defer solved.deinit();

    const actual = solved.output.actual_path orelse solved.output.restored_root orelse state.src_working_dir orelse workspace.src_dir;
    const dup = state.allocator.dupe(u8, actual) catch {
        return state.ctx.fail(BuildError.OutOfMemory, actual, "failed to copy source dir");
    };
    if (state.src_working_dir_buffer) |buf| state.allocator.free(buf);
    state.src_working_dir = dup;
    state.src_working_dir_buffer = dup;
    try recordNodeResult(state, .source_unpack, solved.execution, .source_unpack, solved.output.key_hex, solved.output.digest_hex, solved.output.actual_subpath);
    if (solved.execution == .restored_from_cache) {
        const segments = [_]ui.Segment{
            .{ .text = "source tree ", .kind = .normal },
            .{ .text = "restored from cache", .kind = .success },
            .{ .text = ": ", .kind = .normal },
            .{ .text = solved.output.digest_hex, .kind = .detail },
        };
        emit.logSegmentsSeverity(state.ctx, .prepare, .info, &segments);
    } else {
        const segments = [_]ui.Segment{
            .{ .text = "source tree ", .kind = .normal },
            .{ .text = "cached", .kind = .success },
            .{ .text = ": ", .kind = .normal },
            .{ .text = solved.output.digest_hex, .kind = .detail },
        };
        emit.logSegmentsSeverity(state.ctx, .prepare, .info, &segments);
    }
}

fn mapBuildCacheError(ctx: *mere.Context, subject: []const u8, details: []const u8, err: anyerror) BuildError {
    const diag = ctx.getDiagnosticContext();
    if (diag.subject == null and diag.details == null) {
        ctx.setDiagnosticContext(subject, details);
    }
    return switch (err) {
        error.OutOfMemory => BuildError.OutOfMemory,
        error.PermissionDenied => BuildError.PermissionDenied,
        error.InvalidInput => BuildError.InvalidInput,
        else => BuildError.FileSystem,
    };
}

fn recordNodeResult(
    state: *BuildExecutionState,
    node_kind: artifact_model.NodeKind,
    execution_kind: artifact_model.NodeExecutionKind,
    artifact_kind: artifact_model.ArtifactKind,
    key_hex: []const u8,
    digest_hex: []const u8,
    actual_subpath: ?[]const u8,
) BuildError!void {
    var node = artifact_model.BuildNode.init(
        state.allocator,
        node_kind,
        execution_kind,
        key_hex,
        artifact_kind,
        digest_hex,
        actual_subpath,
    ) catch {
        return state.ctx.fail(BuildError.OutOfMemory, key_hex, "failed to record build node");
    };
    errdefer node.deinit();

    state.execution.recordNode(state.allocator, node) catch {
        return state.ctx.fail(BuildError.OutOfMemory, key_hex, "failed to append build node");
    };
}

fn recordPackageArchiveNode(
    ptr: *anyopaque,
    execution_kind: artifact_model.NodeExecutionKind,
    key_hex: []const u8,
    digest_hex: []const u8,
) anyerror!void {
    const state: *BuildExecutionState = @ptrCast(@alignCast(ptr));
    try recordNodeResult(state, .package_archive, execution_kind, .package_archive, key_hex, digest_hex, null);
}

fn prepareEnvironment(state: *BuildExecutionState, parsed_recipe: *const recipe.Recipe, workspace: *const workspace_manager.Workspace) BuildError!*std.process.Environ.Map {
    const allocator = state.allocator;
    const ctx = state.ctx;

    const src_dir = state.src_working_dir orelse workspace.src_dir;
    var host_env = build_environment.createHostBuildEnv(ctx, .{
        .sources_dir = workspace.sources_dir,
        .build_dir = src_dir,
        .destdir = workspace.destdir,
        .tmp_dir = workspace.tmp_dir,
        .recipe_env = parsed_recipe.env.items,
    }) catch |err| {
        return ctx.fail(if (err == error.OutOfMemory) BuildError.OutOfMemory else BuildError.FileSystem, workspace.recipe_root, "failed to build host environment");
    };
    errdefer host_env.deinit();

    const pkg_install_dir = std.fs.path.join(allocator, &.{ workspace.recipe_root, "pkg", "install" }) catch {
        return ctx.fail(BuildError.OutOfMemory, workspace.recipe_root, "failed to alloc package install dir");
    };
    errdefer allocator.free(pkg_install_dir);

    if (state.host_env) |*existing| {
        existing.deinit();
        state.host_env = null;
    }
    if (state.pkg_install_dir) |existing_pkg| {
        allocator.free(existing_pkg);
        state.pkg_install_dir = null;
    }

    state.host_env = host_env;
    state.pkg_install_dir = pkg_install_dir;

    const env_ptr = &state.host_env.?;
    return env_ptr;
}

fn installDependencies(state: *BuildExecutionState, parsed_recipe: *const recipe.Recipe) BuildError!void {
    if (parsed_recipe.depends.items.len == 0) {
        return;
    }

    const ctx = state.ctx;

    const client_for_install = state.download_client orelse {
        return ctx.fail(BuildError.InvalidInput, "download_client", "missing download client");
    };

    if (state.build_profile_instance) |*profile| {
        return restoreOrInstallDependenciesToBuildProfile(state, parsed_recipe, profile, client_for_install);
    }

    return ctx.fail(BuildError.InvalidInput, "build_profile", "missing build profile for dependency installation");
}

const install_mod = @import("install.zig");

fn createRepoCachesForBuild(ctx: *mere.Context, config: *const config_mod.Config) BuildError!std.ArrayList(*RepoCache) {
    return repo_sources.createCaches(ctx, config) catch |err| {
        const diag = ctx.getDiagnosticContext();
        if (diag.subject == null and diag.details == null) {
            ctx.setDiagnosticContext("config", "failed to create repo caches from config");
        }
        return switch (err) {
            error.OutOfMemory => BuildError.OutOfMemory,
            error.Network => BuildError.Network,
            error.PermissionDenied, error.AccessDenied => BuildError.PermissionDenied,
            error.FileSystem, error.SystemResources, error.Unexpected, error.Canceled => BuildError.FileSystem,
            error.SignatureInvalid, error.InvalidKey, error.VerifyFailed => BuildError.InvalidInput,
            error.CorruptData => BuildError.FileSystem,
            error.InvalidInput => BuildError.InvalidInput,
        };
    };
}

test "createRepoCachesForBuild preserves a pre-existing diagnostic context on failure" {
    // Regression: this catch used to unconditionally overwrite whatever diagnostic
    // context was already set (e.g. by repo_sources.createCaches failing on a
    // specific repo) with a generic "config"/"failed to create repo caches from
    // config", inconsistent with mapBuildCacheError's guarded pattern elsewhere in
    // this file. The diagnostic is set manually here (rather than relying on a
    // specific real inner failure) so the test doesn't depend on which allocation
    // inside repo_sources.createCaches happens to fail - only on whether an
    // already-present diagnostic survives.
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    var config = config_mod.Config.init(&test_env.ctx, test_env.ctx.allocator);
    defer config.deinit();
    const repo_cfg = try th.createTestRepoConfig(test_env.ctx.allocator, "test-repo", "https://example.test/repo");
    try config.repos.append(test_env.ctx.allocator, repo_cfg);

    const real_allocator = test_env.ctx.allocator;

    // Learn the real allocation count for a fully successful call (no failures
    // injected) purely to bound the scan below - repo_sources.createCaches has
    // several early paths that catch an allocation failure internally and
    // degrade gracefully rather than propagating an error, so the first
    // fail_index isn't guaranteed to make the overall call fail.
    var counting_allocator = std.testing.FailingAllocator.init(real_allocator, .{});
    test_env.ctx.allocator = counting_allocator.allocator();
    var warm_caches = try createRepoCachesForBuild(&test_env.ctx, &config);
    destroyRepoCachesForBuild(&test_env.ctx, &warm_caches);
    test_env.ctx.allocator = real_allocator;
    const total_allocs = counting_allocator.alloc_index;

    var found = false;
    var idx: usize = 0;
    while (idx < total_allocs) : (idx += 1) {
        test_env.ctx.resetDiagnostics();
        test_env.ctx.setDiagnosticContext("preexisting-subject", "preexisting-details");

        var failing_allocator = std.testing.FailingAllocator.init(real_allocator, .{ .fail_index = idx });
        test_env.ctx.allocator = failing_allocator.allocator();
        const result = createRepoCachesForBuild(&test_env.ctx, &config);
        test_env.ctx.allocator = real_allocator;

        if (result) |*caches| {
            var mutable_caches = caches.*;
            destroyRepoCachesForBuild(&test_env.ctx, &mutable_caches);
            continue;
        } else |_| {}

        const diag = test_env.ctx.getDiagnosticContext();
        try std.testing.expectEqualStrings("preexisting-subject", diag.subject.?);
        try std.testing.expectEqualStrings("preexisting-details", diag.details.?);
        found = true;
        break;
    }

    try std.testing.expect(found);
}

fn destroyRepoCachesForBuild(ctx: *mere.Context, repocaches: *std.ArrayList(*RepoCache)) void {
    for (repocaches.items) |rc| {
        rc.deinit();
        ctx.allocator.destroy(rc);
    }
    repocaches.deinit(ctx.allocator);
}

fn restoreOrInstallDependenciesToBuildProfile(
    state: *BuildExecutionState,
    parsed_recipe: *const recipe.Recipe,
    profile: *build_profile.BuildProfile,
    client: download.TransferClient,
) BuildError!void {
    const ctx = state.ctx;
    const config = ctx.configuration orelse {
        return ctx.fail(BuildError.InvalidInput, "config", "no configuration loaded for dependency installation");
    };

    var repocaches = try createRepoCachesForBuild(ctx, &config);
    defer destroyRepoCachesForBuild(ctx, &repocaches);

    // Resolve dependencies up front — the cache key needs the actual
    // resolved package versions, not just the recipe's dependency names.
    // Otherwise a repo sync that bumps a dependency's version is invisible
    // to the cache and a stale profile gets served forever.
    var resolution = install_mod.resolveDependencyTokens(
        ctx,
        repocaches.items,
        parsed_recipe.depends.items,
        client,
        false, // force_sync
    ) catch |err| {
        if (ctx.diagnostic_context == null) {
            ctx.setDiagnosticContext(parsed_recipe.name, "failed to resolve dependency versions");
        }
        return switch (err) {
            error.OutOfMemory => BuildError.OutOfMemory,
            error.PermissionDenied => BuildError.PermissionDenied,
            error.CorruptData => BuildError.DependencyInstallFailed,
            else => BuildError.DependencyInstallFailed,
        };
    };
    defer resolution.deinit();

    var resolved_deps: std.ArrayList(build_cache.ResolvedDependency) = .empty;
    defer resolved_deps.deinit(state.allocator);
    for (resolution.plan.sorted) |resolved| {
        const name = resolved.pkg.name orelse continue;
        resolved_deps.append(state.allocator, .{ .name = name, .content_hash = resolved.pkg.content_hash }) catch return BuildError.OutOfMemory;
    }

    var restored_profile = cache_solver.restore(
        state.allocator,
        ctx,
        cache_solver.restoreProfileTreeRequest(
            state.cache,
            parsed_recipe,
            &config,
            profile.root(),
            resolved_deps.items,
        ),
    ) catch |err| {
        return mapBuildCacheError(ctx, profile.root(), "failed to restore dependency profile cache", err);
    };
    if (restored_profile) |*result| {
        defer result.deinit();
        const hit = result.node;
        try recordNodeResult(state, .profile_realize, .restored_from_cache, .profile_tree, hit.key_hex, hit.digest_hex, hit.actual_subpath);
        emitBuildCacheDigest(ctx, "dependency profile", true, hit.digest_hex);
        return;
    }

    try installDependenciesToBuildProfile(state, parsed_recipe, profile, client, repocaches.items);

    var stored = cache_solver.persist(
        state.allocator,
        ctx,
        cache_solver.persistProfileTreeRequest(
            parsed_recipe,
            &config,
            profile.root(),
            resolved_deps.items,
        ),
    ) catch |err| {
        return mapBuildCacheError(ctx, profile.root(), "failed to persist dependency profile cache", err);
    };
    defer stored.deinit();
    try recordNodeResult(state, .profile_realize, .executed, .profile_tree, stored.key_hex, stored.digest_hex, stored.actual_subpath);
    emitBuildCacheDigest(ctx, "dependency profile", false, stored.digest_hex);
}

/// Install dependencies to the build profile. `repocaches` is already
/// built and (via the resolve pass just done) already synced within its
/// TTL, so this doesn't need to build or sync its own.
fn installDependenciesToBuildProfile(
    state: *BuildExecutionState,
    parsed_recipe: *const recipe.Recipe,
    profile: *build_profile.BuildProfile,
    client: download.TransferClient,
    repocaches: []*RepoCache,
) BuildError!void {
    const ctx = state.ctx;

    ctx.debug("installing {d} dependencies to build profile", .{parsed_recipe.depends.items.len});

    const config = ctx.configuration orelse {
        return ctx.fail(BuildError.InvalidInput, "config", "no configuration loaded for dependency installation");
    };

    config.validate() catch |err| {
        if (err == error.OutOfMemory) return BuildError.OutOfMemory;
        return ctx.remapOrFail(err, BuildError.InvalidInput, "config", @errorName(err));
    };

    // Install all dependency roots in one pass to avoid repeated repo sync churn.
    install_mod.installPackagesToProfile(
        ctx,
        repocaches,
        parsed_recipe.depends.items,
        client,
        false, // verify_store
        false, // force_sync
        null, // profile_name (not creating a generation)
        profile.root(), // target_profile_path
    ) catch |err| {
        if (ctx.diagnostic_context == null) {
            ctx.setDiagnosticContext(parsed_recipe.name, "failed to install dependencies to profile");
        }
        return switch (err) {
            error.OutOfMemory => BuildError.OutOfMemory,
            error.PermissionDenied => BuildError.PermissionDenied,
            error.CorruptData => BuildError.DependencyInstallFailed,
            else => BuildError.DependencyInstallFailed,
        };
    };
}

fn executePhases(
    state: *BuildExecutionState,
    parsed_recipe: *const recipe.Recipe,
    host_env: *std.process.Environ.Map,
    workspace: *const workspace_manager.Workspace,
) BuildError!void {
    const working_dir = state.src_working_dir orelse {
        state.ctx.setDiagnosticContext("working_dir", "missing source working directory");
        return BuildError.InvalidInput;
    };
    // Note: Don't set diagnostic context here - the CLI already sets context with recipe_path
    // which is valid for the entire CLI handler. Setting context here with parsed_recipe.name
    // would require duplication since the recipe may be freed before CLI reads the context.

    return restoreOrExecutePhases(state, parsed_recipe, working_dir, host_env, workspace);
}

fn restoreOrExecutePhases(
    state: *BuildExecutionState,
    parsed_recipe: *const recipe.Recipe,
    host_working_dir: []const u8,
    host_env: *std.process.Environ.Map,
    workspace: *const workspace_manager.Workspace,
) BuildError!void {
    var exec_ctx = try prepareNamespaceExecution(state, host_working_dir, workspace);
    defer exec_ctx.deinit();

    const profile_tree_hash = hash.calculateStoreContentHash(state.allocator, exec_ctx.profile_root, null) catch |err| {
        return switch (err) {
            error.OutOfMemory => state.ctx.fail(BuildError.OutOfMemory, exec_ctx.profile_root, "failed to hash build profile"),
            error.PermissionDenied => state.ctx.fail(BuildError.PermissionDenied, exec_ctx.profile_root, "failed to hash build profile"),
            else => state.ctx.fail(BuildError.FileSystem, exec_ctx.profile_root, "failed to hash build profile"),
        };
    };
    defer state.allocator.free(profile_tree_hash);
    return executePreparedPhases(state, parsed_recipe, workspace, &exec_ctx, host_env, profile_tree_hash);
}

fn executePreparedPhases(
    state: *BuildExecutionState,
    parsed_recipe: *const recipe.Recipe,
    workspace: *const workspace_manager.Workspace,
    exec_ctx: *NamespaceExecutionContext,
    host_env: *std.process.Environ.Map,
    profile_tree_hash: []const u8,
) BuildError!void {
    const phases = [_]struct { name: []const u8, script: ?[]const u8 }{
        .{ .name = "prepare", .script = parsed_recipe.prepare },
        .{ .name = "build", .script = parsed_recipe.build_phase },
        .{ .name = "check", .script = parsed_recipe.check },
        .{ .name = "install", .script = parsed_recipe.install_phase },
    };

    // Phase scripts can read every declared source through MERE_SOURCES_DIR,
    // not only the first one unpacked into src_dir. Hash that directory once;
    // the phases do not modify it.
    const sources_dir_hash = hash.calculateStoreContentHash(state.allocator, workspace.sources_dir, null) catch |err| {
        return switch (err) {
            error.OutOfMemory => state.ctx.fail(BuildError.OutOfMemory, workspace.sources_dir, "failed to hash sources directory"),
            error.PermissionDenied => state.ctx.fail(BuildError.PermissionDenied, workspace.sources_dir, "failed to hash sources directory"),
            else => state.ctx.fail(BuildError.FileSystem, workspace.sources_dir, "failed to hash sources directory"),
        };
    };
    defer state.allocator.free(sources_dir_hash);

    for (phases) |phase| {
        const phase_script = phase.script orelse continue;
        if (phase_script.len == 0) continue;
        const unpacked_tree_hash = hash.calculateStoreContentHash(state.allocator, workspace.src_dir, null) catch |err| {
            return switch (err) {
                error.OutOfMemory => state.ctx.fail(BuildError.OutOfMemory, workspace.src_dir, "failed to hash source tree"),
                error.PermissionDenied => state.ctx.fail(BuildError.PermissionDenied, workspace.src_dir, "failed to hash source tree"),
                else => state.ctx.fail(BuildError.FileSystem, workspace.src_dir, "failed to hash source tree"),
            };
        };
        defer state.allocator.free(unpacked_tree_hash);

        // The phase key takes one source identity covering both inputs.
        const source_tree_hash = state.allocator.print("unpacked={s}\nsources={s}", .{ unpacked_tree_hash, sources_dir_hash }) catch {
            return state.ctx.fail(BuildError.OutOfMemory, phase.name, "failed to build source identity");
        };
        defer state.allocator.free(source_tree_hash);

        const phase_output_dir = if (std.mem.eql(u8, phase.name, "install")) workspace.destdir else workspace.src_dir;
        const phase_artifact_kind = artifact_model.phaseOutputKind(phase.name) orelse {
            return state.ctx.fail(BuildError.InvalidInput, phase.name, "unsupported phase artifact kind");
        };
        const phase_node_kind = artifact_model.phaseNodeKind(phase.name) orelse {
            return state.ctx.fail(BuildError.InvalidInput, phase.name, "unsupported phase node kind");
        };
        const phase_env = phaseEnvVars(parsed_recipe, phase.name);
        var restored = cache_solver.restore(
            state.allocator,
            state.ctx,
            cache_solver.restorePhaseOutputRequest(
                state.cache,
                phase.name,
                phase_script,
                parsed_recipe.env.items,
                phase_env,
                source_tree_hash,
                profile_tree_hash,
                exec_ctx.ns_working_dir,
                phaseNetworkDenied(state, parsed_recipe),
                phase_output_dir,
            ),
        ) catch |err| {
            return mapBuildCacheError(state.ctx, phase_output_dir, "failed to restore phase cache", err);
        };
        if (restored) |*result| {
            defer result.deinit();
            const hit = result.node;
            try recordNodeResult(state, phase_node_kind, .restored_from_cache, phase_artifact_kind, hit.key_hex, hit.digest_hex, hit.actual_subpath);
            emit.stepStartLast(exec_ctx.ctx, .build, phase.name, true);
            emit.stepEnd(exec_ctx.ctx, .build, phase.name, true);
            emitBuildPhaseCacheDigest(state.ctx, phase.name, true, hit.digest_hex);
            continue;
        }

        try runOneNamespacePhase(state, parsed_recipe, workspace, exec_ctx, host_env, phase.name, phase.script);

        var stored = cache_solver.persist(
            state.allocator,
            state.ctx,
            cache_solver.persistPhaseOutputRequest(
                phase.name,
                phase_script,
                parsed_recipe.env.items,
                phase_env,
                source_tree_hash,
                profile_tree_hash,
                exec_ctx.ns_working_dir,
                phaseNetworkDenied(state, parsed_recipe),
                phase_output_dir,
            ),
        ) catch |err| {
            return mapBuildCacheError(state.ctx, phase_output_dir, "failed to persist phase cache", err);
        };
        defer stored.deinit();
        try recordNodeResult(state, phase_node_kind, .executed, phase_artifact_kind, stored.key_hex, stored.digest_hex, stored.actual_subpath);
        emitBuildPhaseCacheDigest(state.ctx, phase.name, false, stored.digest_hex);
    }
}

const NamespaceExecutionContext = struct {
    allocator: std.mem.Allocator,
    ctx: *mere.Context,
    profile_root: []const u8,
    ns_working_dir: []const u8,
    output_capture: ScriptOutputCapture,

    fn deinit(self: *NamespaceExecutionContext) void {
        self.output_capture.deinit();
        self.allocator.free(self.ns_working_dir);
        self.allocator.free(self.profile_root);
    }
};

fn prepareNamespaceExecution(
    state: *BuildExecutionState,
    host_working_dir: []const u8,
    workspace: *const workspace_manager.Workspace,
) BuildError!NamespaceExecutionContext {
    const allocator = state.allocator;
    const ctx = state.ctx;

    const profile_root = if (state.build_profile_instance) |*profile|
        allocator.dupe(u8, profile.root()) catch {
            return ctx.fail(BuildError.OutOfMemory, "profile_root", "failed to copy build profile root");
        }
    else
        resolveSystemProfileRoot(allocator, ctx.root_path) catch {
            return ctx.fail(BuildError.OutOfMemory, "profile_root", "failed to resolve system profile root");
        };
    errdefer allocator.free(profile_root);

    std.Io.Dir.accessAbsolute(path_mod.currentIo(), profile_root, .{}) catch |err| return switch (err) {
        error.FileNotFound => ctx.fail(BuildError.InvalidInput, profile_root, "profile not found"),
        error.AccessDenied => ctx.fail(BuildError.PermissionDenied, profile_root, "no permission to read the profile"),
        else => ctx.failFmt(BuildError.FileSystem, profile_root, "failed to read the profile: {s}", .{@errorName(err)}),
    };

    ctx.debug("using profile for namespace: {s}", .{profile_root});

    const ns_working_dir = namespace_paths.translateWorkspacePathToNamespace(allocator, host_working_dir, workspace.recipe_root) catch {
        return ctx.fail(BuildError.OutOfMemory, host_working_dir, "failed to translate working dir for namespace");
    };
    errdefer allocator.free(ns_working_dir);

    const log_path = buildLogPath(allocator, workspace.recipe_root) catch {
        return ctx.fail(BuildError.OutOfMemory, workspace.recipe_root, "failed to build the build log path");
    };
    defer allocator.free(log_path);
    const output_capture = ScriptOutputCapture.init(ctx, log_path);
    if (output_capture.log_file != null) {
        const log_segments = [_]ui.Segment{
            .{ .text = "log ", .kind = .normal },
            .{ .text = "writing", .kind = .success },
            .{ .text = ": ", .kind = .normal },
            .{ .text = log_path, .kind = .detail },
        };
        emit.logSegmentsSeverity(ctx, .build, .info, &log_segments);
    }

    return NamespaceExecutionContext{
        .allocator = allocator,
        .ctx = ctx,
        .profile_root = profile_root,
        .ns_working_dir = ns_working_dir,
        .output_capture = output_capture,
    };
}

/// Whether the prepare, build, check and install phases run without network
/// access: requested for the build and not declared by the recipe.
fn phaseNetworkDenied(state: *const BuildExecutionState, parsed_recipe: *const recipe.Recipe) bool {
    return state.no_network and !parsed_recipe.needs_network;
}

fn runOneNamespacePhase(
    state: *BuildExecutionState,
    parsed_recipe: *const recipe.Recipe,
    workspace: *const workspace_manager.Workspace,
    exec_ctx: *NamespaceExecutionContext,
    host_env: *std.process.Environ.Map,
    phase_name: []const u8,
    phase_script_opt: ?[]const u8,
) BuildError!void {
    const phase_script = phase_script_opt orelse return;
    if (phase_script.len == 0) return;

    emit.stepStartLast(exec_ctx.ctx, .build, phase_name, true);
    var phase_step_open = true;
    errdefer if (phase_step_open) emit.stepEnd(exec_ctx.ctx, .build, phase_name, false);

    const phase_script_full = exec_ctx.allocator.print(
        \\cd {s}
        \\trap 'retval=$?; trap - 0; if [ "$retval" -ne 0 ]; then echo "Build failed. Spawning debug shell..."; echo "Exit the shell to continue."; /bin/sh -i || :; fi; exit "$retval"' 0
        \\set -e
        \\{s}
    ,
        .{ exec_ctx.ns_working_dir, phase_script },
    ) catch {
        return exec_ctx.ctx.fail(BuildError.OutOfMemory, "phase_script", "failed to build phase script");
    };
    defer exec_ctx.allocator.free(phase_script_full);
    const cmd_args = [_][]const u8{ "/bin/sh", "-e", "-c", phase_script_full };
    exec_ctx.ctx.debug("full command: {s}", .{phase_script_full});

    const phase_env = phaseEnvVars(parsed_recipe, phase_name);
    var host_phase_env = build_environment.createPhaseHostEnv(exec_ctx.ctx, host_env, phase_env) catch |err| {
        return exec_ctx.ctx.fail(
            if (err == error.OutOfMemory) BuildError.OutOfMemory else BuildError.FileSystem,
            phase_name,
            "failed to build phase environment",
        );
    };
    defer host_phase_env.deinit();

    var ns_env_map = namespace_paths.createNamespaceEnvMap(exec_ctx.allocator, &host_phase_env, workspace.recipe_root) catch {
        return exec_ctx.ctx.fail(BuildError.OutOfMemory, phase_name, "failed to build namespace environment");
    };
    defer ns_env_map.deinit();

    const envp = envMapToCArray(exec_ctx.allocator, &ns_env_map) catch {
        return exec_ctx.ctx.fail(BuildError.OutOfMemory, phase_name, "failed to build envp array");
    };
    defer freeCEnvArray(exec_ctx.allocator, envp);

    const mere_root_path = std.fs.path.join(exec_ctx.allocator, &.{ exec_ctx.ctx.root(), "mere" }) catch {
        return exec_ctx.ctx.fail(BuildError.OutOfMemory, phase_name, "failed to build mere_root path");
    };
    defer exec_ctx.allocator.free(mere_root_path);

    const opts = namespace.EnvOptions{
        .profile_root = exec_ctx.profile_root,
        .command = &cmd_args,
        .cwd = "/work",
        .workspace = workspace.recipe_root,
        .needs_root = parsed_recipe.needs_root,
        .no_etc_overlay = false,
        .env = envp,
        .output_handler = .{
            .ctx = @ptrCast(&exec_ctx.output_capture),
            .handleFn = ScriptOutputCapture.handleChunk,
        },
        .mere_root = mere_root_path,
        .no_network = phaseNetworkDenied(state, parsed_recipe),
    };

    const details_before = state.ctx.getDiagnosticContext().details;
    const exit_code = state.namespace_runner(exec_ctx.ctx, .build, opts) catch |err| {
        // Namespace setup reports the failing operation and cause; keep that,
        // and name only the error when it reported nothing new.
        if (!namespace.reportedDetails(state.ctx, details_before)) {
            state.ctx.setDiagnosticContextFmt("namespace", "failed to fork and enter env: {s}", .{@errorName(err)});
        }
        return switch (err) {
            namespace.EnvError.UserNamespacesDisabled => BuildError.PermissionDenied,
            namespace.EnvError.ProfileNotFound => BuildError.InvalidInput,
            namespace.EnvError.WorkspaceNotFound => BuildError.InvalidInput,
            else => BuildError.PhaseExecutionFailed,
        };
    };

    if (exit_code != 0) {
        phase_step_open = false;
        if (opts.no_network) emitNetworkDeniedHint(exec_ctx.ctx);
        return handlePhaseFailure(state, workspace, exec_ctx.ctx, phase_name, exit_code);
    }

    emit.stepEnd(exec_ctx.ctx, .build, phase_name, true);
    phase_step_open = false;
}

/// A failed phase that ran without network access may have failed because of it.
fn emitNetworkDeniedHint(ctx: *mere.Context) void {
    const segments = [_]ui.Segment{
        .{ .text = "network access was disabled for this phase (--no-network); ", .kind = .normal },
        .{ .text = "if the recipe must download, set needs-network true", .kind = .detail },
    };
    emit.logSegmentsSeverity(ctx, .build, .warn, &segments);
}

/// Show the nodes the build ran or restored, under --verbose.
fn logExecutionTrace(state: *const BuildExecutionState, ctx: *mere.Context) void {
    if (!ctx.verbose) return;
    if (state.execution.formatSummaryAlloc(state.allocator)) |summary| {
        defer state.allocator.free(summary);
        ctx.debug("execution trace: {s}", .{summary});
    } else |err| ctx.debug("no execution trace: {s}", .{@errorName(err)});
}

fn handlePhaseFailure(
    state: *BuildExecutionState,
    workspace: *const workspace_manager.Workspace,
    ctx: *mere.Context,
    phase_name: []const u8,
    exit_code: u8,
) BuildError {
    emit.stepEnd(ctx, .build, phase_name, false);

    logExecutionTrace(state, ctx);

    if (state.build_profile_instance) |*profile| {
        profile.preserve();
        state.build_profile_instance = null;
    }

    const preserved_segments = [_]ui.Segment{
        .{ .text = "build workspace ", .kind = .normal },
        .{ .text = "preserved", .kind = .warn },
        .{ .text = ": ", .kind = .normal },
        .{ .text = workspace.recipe_root, .kind = .detail },
    };
    emit.logSegmentsSeverity(ctx, .build, .warn, &preserved_segments);
    ctx.setDiagnosticContextFmt(
        workspace.recipe_root,
        "build phase '{s}' failed with exit code {d}",
        .{ phase_name, exit_code },
    );

    return BuildError.PhaseExecutionFailed;
}

fn phaseEnvVars(parsed_recipe: *const recipe.Recipe, phase_name: []const u8) []const recipe.KV {
    if (std.mem.eql(u8, phase_name, "prepare")) return parsed_recipe.prepare_env.items;
    if (std.mem.eql(u8, phase_name, "build")) return parsed_recipe.build_env.items;
    if (std.mem.eql(u8, phase_name, "check")) return parsed_recipe.check_env.items;
    if (std.mem.eql(u8, phase_name, "install")) return parsed_recipe.install_env.items;
    return &.{};
}

fn resolveSystemProfileRoot(allocator: std.mem.Allocator, root_path: []const u8) ![]const u8 {
    return std.fs.path.join(allocator, &.{ root_path, "mere", "profiles", "system", "current" });
}

const ScriptOutputCapture = struct {
    ctx: *mere.Context,
    log_file: ?std.Io.File = null,

    fn init(ctx: *mere.Context, log_path: []const u8) ScriptOutputCapture {
        const created = std.Io.Dir.createFileAbsolute(path_mod.currentIo(), log_path, .{ .truncate = true });
        return .{
            .ctx = ctx,
            .log_file = ctx.valueOrIgnore(created, "creating the build log, which then is not written"),
        };
    }

    fn deinit(self: *ScriptOutputCapture) void {
        if (self.log_file) |file| {
            file.close(path_mod.currentIo());
            self.log_file = null;
        }
    }

    fn handleChunk(ctx_ptr: *anyopaque, bytes: []const u8, is_stderr: bool) void {
        const self: *ScriptOutputCapture = @ptrCast(@alignCast(ctx_ptr));
        self.onChunk(bytes, is_stderr);
    }

    fn onChunk(self: *ScriptOutputCapture, bytes: []const u8, is_stderr: bool) void {
        const io = path_mod.currentIo();
        if (self.log_file) |file| {
            if (self.ctx.valueOrIgnore(file.writeStreamingAll(io, bytes), "writing the build log, which stops here") == null) {
                // Stop at the first failure, so the log ends where it went
                // wrong and --verbose names the failure once.
                file.close(io);
                self.log_file = null;
            }
        }
        const stream = if (is_stderr) std.Io.File.stderr() else std.Io.File.stdout();
        self.ctx.ignore(stream.writeStreamingAll(io, bytes), "passing build script output through to the terminal");
    }
};

fn emitPackageMetadataReport(
    ctx: *mere.Context,
    pkg_name: []const u8,
    files_copied: usize,
    staging_dir: []const u8,
) void {
    // The report is only information, so it leaves this record as it was.
    const prior_record = ctx.diagnostic_context;
    var pkg_meta = meta.readFile(ctx, staging_dir) catch |err| {
        defer ctx.diagnostic_context = prior_record;
        var files_buf: ui.DecimalBuffer = undefined;
        const files_text = ui.decimal(&files_buf, files_copied);
        const unavailable_segments = [_]ui.Segment{
            .{ .text = "report ", .kind = .normal },
            .{ .text = pkg_name, .kind = .detail },
            .{ .text = ": files=", .kind = .normal },
            .{ .text = files_text, .kind = .detail },
            .{ .text = " metadata ", .kind = .normal },
            .{ .text = "unavailable", .kind = .warn },
            .{ .text = " (", .kind = .normal },
            .{ .text = ctx.reasonFor(err), .kind = .detail },
            .{ .text = ")", .kind = .normal },
        };
        emit.logSegmentsSeverity(ctx, .build, .warn, &unavailable_segments);
        return;
    };
    defer pkg_meta.deinit();

    var files_buf: ui.DecimalBuffer = undefined;
    var deps_buf: ui.DecimalBuffer = undefined;
    var provs_buf: ui.DecimalBuffer = undefined;
    const files_text = ui.decimal(&files_buf, files_copied);
    const deps_text = ui.decimal(&deps_buf, pkg_meta.dependencies.items.len);
    const provs_text = ui.decimal(&provs_buf, pkg_meta.provisions.items.len);
    const report_segments = [_]ui.Segment{
        .{ .text = "report ", .kind = .normal },
        .{ .text = pkg_name, .kind = .detail },
        .{ .text = ": files=", .kind = .normal },
        .{ .text = files_text, .kind = .detail },
        .{ .text = " deps=", .kind = .normal },
        .{ .text = deps_text, .kind = .detail },
        .{ .text = " provides=", .kind = .normal },
        .{ .text = provs_text, .kind = .detail },
    };
    emit.logSegmentsSeverity(ctx, .build, .info, &report_segments);

    const dep_limit = @min(pkg_meta.dependencies.items.len, ReportListLimit);
    var di: usize = 0;
    while (di < dep_limit) : (di += 1) {
        const dep = pkg_meta.dependencies.items[di];
        const dep_segments = [_]ui.Segment{
            .{ .text = "  dep ", .kind = .normal },
            .{ .text = dep.dep_type.toNodeName(), .kind = .label },
            .{ .text = ": ", .kind = .normal },
            .{ .text = dep.value, .kind = .detail },
        };
        emit.logSegmentsSeverity(ctx, .build, .info, &dep_segments);
    }
    if (pkg_meta.dependencies.items.len > dep_limit) {
        var more_buf: ui.DecimalBuffer = undefined;
        const more_text = ui.decimal(&more_buf, pkg_meta.dependencies.items.len - dep_limit);
        const dep_more_segments = [_]ui.Segment{
            .{ .text = "  dep ... +", .kind = .normal },
            .{ .text = more_text, .kind = .detail },
            .{ .text = " more", .kind = .normal },
        };
        emit.logSegmentsSeverity(ctx, .build, .info, &dep_more_segments);
    }

    const prov_limit = @min(pkg_meta.provisions.items.len, ReportListLimit);
    var pi: usize = 0;
    while (pi < prov_limit) : (pi += 1) {
        const prov = pkg_meta.provisions.items[pi];
        const prov_segments = [_]ui.Segment{
            .{ .text = "  provide ", .kind = .normal },
            .{ .text = prov.prov_type.toNodeName(), .kind = .label },
            .{ .text = ": ", .kind = .normal },
            .{ .text = prov.value, .kind = .detail },
        };
        emit.logSegmentsSeverity(ctx, .build, .info, &prov_segments);
    }
    if (pkg_meta.provisions.items.len > prov_limit) {
        var more_buf: ui.DecimalBuffer = undefined;
        const more_text = ui.decimal(&more_buf, pkg_meta.provisions.items.len - prov_limit);
        const prov_more_segments = [_]ui.Segment{
            .{ .text = "  provide ... +", .kind = .normal },
            .{ .text = more_text, .kind = .detail },
            .{ .text = " more", .kind = .normal },
        };
        emit.logSegmentsSeverity(ctx, .build, .info, &prov_more_segments);
    }
}

pub fn buildOutputsRoot(ctx: *mere.Context) ![]const u8 {
    return std.fs.path.join(ctx.allocator, &.{ ctx.root(), "mere", "dev", "outputs" });
}

pub fn clearBuildOutputs(ctx: *mere.Context) !usize {
    const output_root = try buildOutputsRoot(ctx);
    defer ctx.allocator.free(output_root);
    const io = path_mod.currentIo();

    var dir = std.Io.Dir.openDirAbsolute(io, output_root, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return 0,
        else => return err,
    };
    defer dir.close(io);

    var removed: usize = 0;
    var iter = dir.iterate();
    while (try iter.next(io)) |entry| {
        switch (entry.kind) {
            .file, .sym_link => {
                try dir.deleteFile(io, entry.name);
                removed += 1;
            },
            .directory => {
                try dir.deleteTree(io, entry.name);
                removed += 1;
            },
            else => {},
        }
    }

    return removed;
}

fn failReadOutputs(ctx: *mere.Context, dir_path: []const u8, err: anyerror) error{ PermissionDenied, FileSystem, OutOfMemory } {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.AccessDenied => ctx.fail(error.PermissionDenied, dir_path, "no permission to read the build outputs"),
        else => ctx.failFmt(error.FileSystem, dir_path, "failed to read the build outputs: {s}", .{@errorName(err)}),
    };
}

/// Find every package archive under the build outputs directory. A
/// directory that cannot be read is an error: leaving it out would import
/// only some of the packages.
pub fn collectBuildOutputPackageArchives(ctx: *mere.Context, out_paths: *std.ArrayList([]const u8)) !void {
    const outputs_dir = try buildOutputsRoot(ctx);
    defer ctx.allocator.free(outputs_dir);
    const io = path_mod.currentIo();

    var dir = std.Io.Dir.openDirAbsolute(io, outputs_dir, .{ .iterate = true }) catch |err| return switch (err) {
        error.FileNotFound => ctx.fail(error.InvalidInput, outputs_dir, "there are no build outputs"),
        else => failReadOutputs(ctx, outputs_dir, err),
    };
    defer dir.close(io);

    var iter = dir.iterate();
    while (iter.next(io) catch |err| return failReadOutputs(ctx, outputs_dir, err)) |entry| {
        if (entry.kind == .directory) {
            const subdir_path = try std.fs.path.join(ctx.allocator, &.{ outputs_dir, entry.name });
            defer ctx.allocator.free(subdir_path);

            var subdir = std.Io.Dir.openDirAbsolute(io, subdir_path, .{ .iterate = true }) catch |err| switch (err) {
                // Removed since it was listed: a new build of the package
                // clears its directory.
                error.FileNotFound => continue,
                else => return failReadOutputs(ctx, subdir_path, err),
            };
            defer subdir.close(io);

            var sub_iter = subdir.iterate();
            while (sub_iter.next(io) catch |err| return failReadOutputs(ctx, subdir_path, err)) |sub_entry| {
                if (sub_entry.kind != .file) continue;
                if (!std.mem.endsWith(u8, sub_entry.name, ".pkg.tar.zst")) continue;

                const pkg_path = try std.fs.path.join(ctx.allocator, &.{ subdir_path, sub_entry.name });
                try out_paths.append(ctx.allocator, pkg_path);
            }
        }
    }

    std.mem.sort([]const u8, out_paths.items, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lessThan);

    if (out_paths.items.len == 0) return ctx.fail(error.InvalidInput, outputs_dir, "there are no build outputs");
}

fn exportPackagedArchives(
    allocator: std.mem.Allocator,
    ctx: *mere.Context,
    packaged_archives: *std.ArrayList([]const u8),
    build_subdir: []const u8,
) !void {
    const output_root = try buildOutputsRoot(ctx);
    defer ctx.allocator.free(output_root);
    const io = path_mod.currentIo();

    const output_dir = try std.fs.path.join(allocator, &.{ output_root, build_subdir });
    defer allocator.free(output_dir);

    // Wipe and recreate so the subdir always reflects exactly this build
    if (std.fs.path.dirname(output_dir)) |parent_dir_path| {
        var parent_dir = try path_mod.makePathAndOpenDir(parent_dir_path);
        defer parent_dir.close(io);
        if (std.Io.Dir.accessAbsolute(io, output_dir, .{})) |_| {
            parent_dir.deleteTree(io, std.fs.path.basename(output_dir)) catch |err| {
                return ctx.fail(
                    if (err == error.OutOfMemory) BuildError.OutOfMemory else BuildError.FileSystem,
                    output_dir,
                    "failed to clean build output directory",
                );
            };
        } else |err| switch (err) {
            error.FileNotFound => {},
            else => {
                return ctx.fail(
                    if (err == error.OutOfMemory) BuildError.OutOfMemory else BuildError.FileSystem,
                    output_dir,
                    "failed to inspect build output directory",
                );
            },
        }
    }

    var output_dir_handle = path_mod.makePathAndOpenDir(output_dir) catch |err| {
        return ctx.fail(
            if (err == error.OutOfMemory) BuildError.OutOfMemory else BuildError.FileSystem,
            output_dir,
            "failed to create build output directory",
        );
    };
    output_dir_handle.close(io);

    var exported: std.ArrayList([]const u8) = .empty;
    defer {
        for (exported.items) |p| allocator.free(p);
        exported.deinit(allocator);
    }

    for (packaged_archives.items) |archive_path| {
        const archive_name = std.fs.path.basename(archive_path);
        const exported_path = try std.fs.path.join(allocator, &.{ output_dir, archive_name });
        errdefer allocator.free(exported_path);

        path_mod.copyFile(archive_path, exported_path) catch |err| {
            allocator.free(exported_path);
            return ctx.fail(
                if (err == error.OutOfMemory) BuildError.OutOfMemory else BuildError.FileSystem,
                archive_path,
                "failed to export package archive from workspace",
            );
        };

        try exported.append(allocator, exported_path);
    }

    for (packaged_archives.items) |archive_path| {
        allocator.free(archive_path);
    }
    packaged_archives.clearRetainingCapacity();

    for (exported.items) |exported_path| {
        try packaged_archives.append(allocator, exported_path);
    }
    exported.clearRetainingCapacity();
}

fn finalizeResult(state: *BuildExecutionState, workspace: *const workspace_manager.Workspace, parsed_recipe: *const recipe.Recipe) !BuildResult {
    state.progress_recorder.completed_steps += 1;

    if (state.progress_cb) |cb| {
        if (cb.on_step) |on_step_fn| {
            const ud = cb.userdata orelse &state.progress_recorder;
            on_step_fn(ud);
        } else if (cb.userdata) |ud| {
            progress_on_step(ud);
        }
    }

    const encountered_error = state.split_staging_errors_encountered or state.packaging_errors_encountered;
    const final_status = if (encountered_error) BuildStatus.partial_failure else BuildStatus.success;

    logExecutionTrace(state, state.ctx);

    if (final_status == .success) {
        const r = parsed_recipe;
        const build_subdir = state.allocator.print("{s}-{s}-{d}-{s}", .{
            r.name, r.version, r.release, r.arch orelse "unknown",
        }) catch return error.OutOfMemory;
        defer state.allocator.free(build_subdir);
        try exportPackagedArchives(state.allocator, state.ctx, &state.packaged_archives, build_subdir);
        for (state.packaged_archives.items) |exported_path| {
            const name = std.fs.path.basename(exported_path);
            const segments = [_]ui.Segment{
                .{ .text = "output", .kind = .normal },
                .{ .text = ": ", .kind = .normal },
                .{ .text = name, .kind = .detail },
            };
            emit.resultSegments(state.ctx, .build, &segments);
        }
    }

    const detail = state.allocator.print("{d} packages", .{state.packaged_archives.items.len}) catch {
        return error.OutOfMemory;
    };
    defer state.allocator.free(detail);
    const finalize_kind: ui.SegmentKind = switch (final_status) {
        .success => .success,
        .partial_failure, .failure => .warn,
    };
    const segments = [_]ui.Segment{
        .{ .text = "build", .kind = .normal },
        .{ .text = " finalized", .kind = finalize_kind },
        .{ .text = ": ", .kind = .normal },
        .{ .text = detail, .kind = .detail },
    };
    // What the build produced and where its log and report are, whether or
    // not every artifact succeeded, is the build's result.
    try emitFinalBuildArtifactPaths(state.ctx, workspace);
    emit.resultSegments(state.ctx, .build, &segments);

    var result = BuildResult{
        .status = final_status,
        .packages_created = state.takePackagedArchives(),
        .allocator = state.allocator,
    };
    errdefer result.deinit();

    return result;
}

fn loadRecipe(state: *BuildExecutionState) BuildError!recipe.Recipe {
    const buf = state.recipe_buf orelse {
        state.ctx.setDiagnosticContext("recipe", "missing recipe buffer");
        return BuildError.InvalidInput;
    };
    const ctx = state.ctx;
    const parsed = recipe.parse(ctx, buf) catch |err| {
        // Preserve error-specific information in diagnostic context before mapping
        const existing = ctx.getDiagnosticContext();
        // If details not already set by recipe parsing, add fallback detail based on error type
        if (existing.details == null) {
            const detail = switch (err) {
                error.MissingKey => "variable not found in recipe or vars",
                error.UnclosedPlaceholder => "unclosed variable placeholder in script",
                error.MalformedPlaceholder => "malformed variable placeholder in script",
                error.ParseFailed => "syntax error in recipe file",
                error.KeyTooLong => "variable key exceeds maximum length",
                error.MissingVars => "vars block not defined in recipe",
                error.InvalidInput => "invalid recipe format",
                else => "recipe parsing failed",
            };
            ctx.setDiagnosticContext(existing.subject orelse "recipe", detail);
        }
        return switch (err) {
            error.OutOfMemory => BuildError.OutOfMemory,
            else => BuildError.InvalidInput,
        };
    };
    state.recipe_loaded = true;
    return parsed;
}

fn progress_on_step(userdata: *ProgressRecorder) void {
    userdata.completed_steps += 1;
}

fn recipeSubject(parsed_recipe: *const recipe.Recipe) ui.Subject {
    return .{ .name = parsed_recipe.name, .version = parsed_recipe.version };
}

const CaptureEmitter = struct {
    emitter: ui.Emitter,
    allocator: std.mem.Allocator,
    lines: std.ArrayList([]const u8),

    pub fn init(allocator: std.mem.Allocator) CaptureEmitter {
        return .{
            .emitter = .{ .emitFn = onEmit },
            .allocator = allocator,
            .lines = .empty,
        };
    }

    pub fn deinit(self: *CaptureEmitter) void {
        for (self.lines.items) |line| {
            self.allocator.free(line);
        }
        self.lines.deinit(self.allocator);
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
            .log_segments => for (event.data.log_segments) |seg| try line.appendSlice(self.allocator, seg.text),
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
};

test "BuildExecutionState init captures orchestrator configuration" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    var request = BuildRequest.init();
    const recipe_text = "recipe {\n    name \"state\"\n    version \"1.0\"\n    release 1\n}\nbuild {\n    script \"true\"\n}\npackage \"state\" {\n    files \"*\"\n}";
    request.recipe_text = recipe_text;
    request.cache_dir = "/tmp/test-cache/mere";
    request.failure_policy = FailurePolicy.ContinueOnError;

    var dummy = th.DummyClient.init(test_env.ctx.allocator);
    defer dummy.deinit();
    var vt: download.TransferClient.VTable = .{ .download_file = th.dummy_download_file };
    const client = download.TransferClient{ .ptr = @ptrCast(&dummy), .vtable = &vt };
    request.download_client = client;

    var recorder = ProgressRecorder{ .completed_steps = 0 };
    var progress_cb = ProgressCallback{ .on_step = &progress_on_step, .userdata = &recorder };
    request.progress_callback = &progress_cb;

    var state = BuildExecutionState.init(test_env.ctx.allocator, &test_env.ctx, request);
    defer state.deinit();

    try std.testing.expect(state.ctx == &test_env.ctx);
    try std.testing.expect(state.recipe_buf != null);
    try std.testing.expect(std.mem.eql(u8, state.recipe_buf.?, recipe_text));
    try std.testing.expect(state.download_client != null);
    try std.testing.expect(state.download_client.?.ptr == request.download_client.?.ptr);
    try std.testing.expect(state.cache_dir != null and std.mem.eql(u8, state.cache_dir.?, request.cache_dir.?));
    try std.testing.expect(state.progress_cb == &progress_cb);
    try std.testing.expect(state.failure_policy == FailurePolicy.ContinueOnError);
    try std.testing.expectEqual(@as(usize, 0), state.progress_recorder.completed_steps);
    try std.testing.expect(state.parsed_recipe == null);
    try std.testing.expect(state.src_working_dir == null);
    try std.testing.expect(state.src_working_dir_buffer == null);
    try std.testing.expect(!state.recipe_loaded);
    try std.testing.expectEqual(@as(usize, 0), state.staged_packages.items.len);
    try std.testing.expect(!state.split_staging_errors_encountered);
    try std.testing.expect(state.stage_package_files_fn == &package_staging.stagePackageFiles);
    try std.testing.expectEqual(@as(usize, 0), state.packaged_archives.items.len);
    try std.testing.expect(!state.packaging_errors_encountered);
    try std.testing.expect(state.create_package_artifact_fn == &defaultCreatePackageArtifact);
}

test "loadRecipe parses recipe buffer and marks state" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const kdl_text =
        \\recipe {
        \\    name "sample"
        \\    version "1.0"
        \\    release 1
        \\    archs "x86_64" "aarch64"
        \\}
        \\build {
        \\    script "true"
        \\}
        \\package "sample" {
        \\    files "usr/bin/*"
        \\}
    ;

    var request = BuildRequest.init();
    request.recipe_text = kdl_text;

    var state = BuildExecutionState.init(test_env.ctx.allocator, &test_env.ctx, request);
    defer state.deinit();

    var parsed = try loadRecipe(&state);
    defer parsed.deinit();

    try std.testing.expect(state.recipe_loaded);
    try std.testing.expect(state.recipe_buf != null);
    try std.testing.expectEqual(@as(usize, 6), parsed.name.len);
    try std.testing.expectEqual(@as(u8, 's'), parsed.name[0]);
    try std.testing.expectEqual(@as(u8, 'a'), parsed.name[1]);
    try std.testing.expectEqual(@as(u8, 'm'), parsed.name[2]);
    try std.testing.expectEqual(@as(u8, 'p'), parsed.name[3]);
    try std.testing.expectEqual(@as(u8, 'l'), parsed.name[4]);
    try std.testing.expectEqual(@as(u8, 'e'), parsed.name[5]);
    try std.testing.expectEqual(@as(usize, 1), parsed.packages.items.len);
}

test "loadRecipe errors when recipe buffer missing" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const request = BuildRequest.init();

    var state = BuildExecutionState.init(test_env.ctx.allocator, &test_env.ctx, request);
    defer state.deinit();

    const err = loadRecipe(&state) catch |e| {
        try std.testing.expectEqual(BuildError.InvalidInput, e);
        try std.testing.expect(!state.recipe_loaded);
        return;
    };
    _ = err;
    try std.testing.expect(false);
}

test "createWorkspace initializes workspace and updates state" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const kdl_text =
        \\recipe {
        \\    name "workspace"
        \\    version "1.0"
        \\    release 1
        \\    archs "x86_64" "aarch64"
        \\}
        \\build {
        \\    script "true"
        \\}
        \\package "workspace" {
        \\    files "usr/bin/*"
        \\}
    ;

    var request = BuildRequest.init();
    request.recipe_text = kdl_text;

    var state = BuildExecutionState.init(test_env.ctx.allocator, &test_env.ctx, request);
    defer state.deinit();

    var parsed = try loadRecipe(&state);
    defer parsed.deinit();
    state.parsed_recipe = &parsed;

    var workspace_stage = try createWorkspace(&state, &parsed);
    defer workspace_stage.deinit();

    const workspace = workspace_stage.workspace;
    try std.testing.expect(state.src_working_dir != null);
    try std.testing.expect(std.mem.eql(u8, state.src_working_dir.?, workspace.src_dir));
    try std.Io.Dir.accessAbsolute(path_mod.currentIo(), workspace.recipe_root, .{});
    try std.Io.Dir.accessAbsolute(path_mod.currentIo(), workspace.sources_dir, .{});
    try std.Io.Dir.accessAbsolute(path_mod.currentIo(), workspace.src_dir, .{});
    try std.Io.Dir.accessAbsolute(path_mod.currentIo(), workspace.destdir, .{});
}

test "downloadSources errors when download client missing" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const kdl_text =
        \\source "https://example.org/archive.tar.gz"
        \\recipe {
        \\    name "nosources"
        \\    version "1.0"
        \\    release 1
        \\    archs "x86_64" "aarch64"
        \\}
        \\build {
        \\    script "true"
        \\}
        \\package "nosources" {
        \\    files "usr/bin/*"
        \\}
    ;

    var request = BuildRequest.init();
    request.recipe_text = kdl_text;

    var state = BuildExecutionState.init(test_env.ctx.allocator, &test_env.ctx, request);
    defer state.deinit();

    var parsed = try loadRecipe(&state);
    defer parsed.deinit();

    var workspace_stage = try createWorkspace(&state, &parsed);
    defer workspace_stage.deinit();

    const err = downloadSources(&state, &parsed, &workspace_stage.workspace) catch |e| {
        try std.testing.expectEqual(BuildError.InvalidInput, e);
        return;
    };
    _ = err;
    try std.testing.expect(false);
}

test "downloadSources succeeds with empty sources" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const kdl_text =
        \\recipe {
        \\    name "emptysources"
        \\    version "1.0"
        \\    release 1
        \\    archs "x86_64" "aarch64"
        \\}
        \\build {
        \\    script "true"
        \\}
        \\package "emptysources" {
        \\    files "usr/bin/*"
        \\}
    ;

    var request = BuildRequest.init();
    request.recipe_text = kdl_text;

    var dummy = th.DummyClient.init(test_env.ctx.allocator);
    defer dummy.deinit();
    var vt: download.TransferClient.VTable = .{ .download_file = th.dummy_download_file };
    const client = download.TransferClient{ .ptr = @ptrCast(&dummy), .vtable = &vt };
    request.download_client = client;

    var state = BuildExecutionState.init(test_env.ctx.allocator, &test_env.ctx, request);
    defer state.deinit();

    var parsed = try loadRecipe(&state);
    defer parsed.deinit();

    var workspace_stage = try createWorkspace(&state, &parsed);
    defer workspace_stage.deinit();

    try downloadSources(&state, &parsed, &workspace_stage.workspace);
}

test "downloadSources resolves local source paths relative to recipe directory" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const local_name = "local.patch";
    const local_content = "dummy patch content\n";
    const local_path = try std.fs.path.join(test_env.ctx.allocator, &.{ test_env.path, local_name });
    defer test_env.ctx.allocator.free(local_path);
    {
        var file = try std.Io.Dir.createFileAbsolute(path_mod.currentIo(), local_path, .{});
        defer file.close(path_mod.currentIo());
        try file.writeStreamingAll(path_mod.currentIo(), local_content);
    }

    const kdl_text =
        \\source "local.patch"
        \\recipe {
        \\    name "localsource"
        \\    version "1.0"
        \\    release 1
        \\    archs "x86_64" "aarch64"
        \\}
        \\build {
        \\    script "true"
        \\}
        \\package "localsource" {
        \\    files "usr/bin/*"
        \\}
    ;

    var request = BuildRequest.init();
    request.recipe_text = kdl_text;
    request.recipe_dir = test_env.path;

    var dummy = th.DummyClient.init(test_env.ctx.allocator);
    defer dummy.deinit();
    var vt: download.TransferClient.VTable = .{ .download_file = th.dummy_download_file };
    const client = download.TransferClient{ .ptr = @ptrCast(&dummy), .vtable = &vt };
    request.download_client = client;

    var state = BuildExecutionState.init(test_env.ctx.allocator, &test_env.ctx, request);
    defer state.deinit();

    var parsed = try loadRecipe(&state);
    defer parsed.deinit();

    var workspace_stage = try createWorkspace(&state, &parsed);
    defer workspace_stage.deinit();

    try downloadSources(&state, &parsed, &workspace_stage.workspace);

    const copied_path = try std.fs.path.join(test_env.ctx.allocator, &.{ workspace_stage.workspace.sources_dir, local_name });
    defer test_env.ctx.allocator.free(copied_path);
    const copied = try std.Io.Dir.readFileAlloc(std.Io.Dir.cwd(), path_mod.currentIo(), copied_path, test_env.ctx.allocator, .limited(1024));
    defer test_env.ctx.allocator.free(copied);
    try std.testing.expectEqualStrings(local_content, copied);
}

test "downloadSources stages recipe directory companion files without source entries" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const companion_name = "service.conf";
    const companion_content = "listen=127.0.0.1\n";
    const companion_path = try std.fs.path.join(test_env.ctx.allocator, &.{ test_env.path, companion_name });
    defer test_env.ctx.allocator.free(companion_path);
    {
        var file = try std.Io.Dir.createFileAbsolute(path_mod.currentIo(), companion_path, .{});
        defer file.close(path_mod.currentIo());
        try file.writeStreamingAll(path_mod.currentIo(), companion_content);
    }

    const kdl_text =
        \\recipe {
        \\    name "companions"
        \\    version "1.0"
        \\    release 1
        \\    archs "x86_64" "aarch64"
        \\}
        \\build {
        \\    script "true"
        \\}
        \\package "companions" {
        \\    files "usr/bin/*"
        \\}
    ;

    var request = BuildRequest.init();
    request.recipe_text = kdl_text;
    request.recipe_dir = test_env.path;

    var state = BuildExecutionState.init(test_env.ctx.allocator, &test_env.ctx, request);
    defer state.deinit();

    var parsed = try loadRecipe(&state);
    defer parsed.deinit();

    var workspace_stage = try createWorkspace(&state, &parsed);
    defer workspace_stage.deinit();

    try downloadSources(&state, &parsed, &workspace_stage.workspace);

    const staged_path = try std.fs.path.join(test_env.ctx.allocator, &.{ workspace_stage.workspace.sources_dir, companion_name });
    defer test_env.ctx.allocator.free(staged_path);
    const staged = try std.Io.Dir.readFileAlloc(std.Io.Dir.cwd(), path_mod.currentIo(), staged_path, test_env.ctx.allocator, .limited(1024));
    defer test_env.ctx.allocator.free(staged);
    try std.testing.expectEqualStrings(companion_content, staged);
}

test "unpackSources leaves state unchanged when recipe has no sources" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const kdl_text =
        \\recipe {
        \\    name "nosources"
        \\    version "1.0"
        \\    release 1
        \\    archs "x86_64" "aarch64"
        \\}
        \\build {
        \\    script "true"
        \\}
        \\package "nosources" {
        \\    files "usr/bin/*"
        \\}
    ;

    var request = BuildRequest.init();
    request.recipe_text = kdl_text;

    var state = BuildExecutionState.init(test_env.ctx.allocator, &test_env.ctx, request);
    defer state.deinit();

    var parsed = try loadRecipe(&state);
    defer parsed.deinit();

    var workspace_stage = try createWorkspace(&state, &parsed);
    defer workspace_stage.deinit();

    const before = state.src_working_dir.?;
    try unpackSources(&state, &parsed, &workspace_stage.workspace);

    try std.testing.expect(state.src_working_dir_buffer == null);
    try std.testing.expect(std.mem.eql(u8, before, state.src_working_dir.?));
    try std.testing.expect(std.mem.eql(u8, workspace_stage.workspace.src_dir, state.src_working_dir.?));
}

test "unpackSources sets actual source dir when source present" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const kdl_text =
        \\source "dummy.txt"
        \\recipe {
        \\    name "withsource"
        \\    version "1.0"
        \\    release 1
        \\    archs "x86_64" "aarch64"
        \\}
        \\build {
        \\    script "true"
        \\}
        \\package "withsource" {
        \\    files "usr/bin/*"
        \\}
    ;

    var request = BuildRequest.init();
    request.recipe_text = kdl_text;

    var state = BuildExecutionState.init(test_env.ctx.allocator, &test_env.ctx, request);
    defer state.deinit();

    var parsed = try loadRecipe(&state);
    defer parsed.deinit();

    var workspace_stage = try createWorkspace(&state, &parsed);
    defer workspace_stage.deinit();

    const src_file_path = try std.fs.path.join(test_env.ctx.allocator, &.{ workspace_stage.workspace.sources_dir, "dummy.txt" });
    defer test_env.ctx.allocator.free(src_file_path);
    var src_file = try std.Io.Dir.createFileAbsolute(path_mod.currentIo(), src_file_path, .{});
    try src_file.writeStreamingAll(path_mod.currentIo(), "dummy");
    src_file.close(path_mod.currentIo());

    try unpackSources(&state, &parsed, &workspace_stage.workspace);

    try std.testing.expect(state.src_working_dir_buffer != null);
    try std.testing.expect(std.mem.eql(u8, workspace_stage.workspace.src_dir, state.src_working_dir.?));
    try std.testing.expect(std.mem.eql(u8, state.src_working_dir_buffer.?, state.src_working_dir.?));

    const dest_file_path = try std.fs.path.join(test_env.ctx.allocator, &.{ state.src_working_dir.?, "dummy.txt" });
    defer test_env.ctx.allocator.free(dest_file_path);
    const dest_file = try path_mod.openExistingFile(dest_file_path);
    dest_file.close(path_mod.currentIo());
}

test "prepareEnvironment populates workspace variables and pkg install dir" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const kdl_text =
        \\recipe {
        \\    name "envtest"
        \\    version "1.0"
        \\    release 1
        \\    archs "x86_64" "aarch64"
        \\}
        \\build {
        \\    env PATH="/bin"
        \\    script "true"
        \\}
        \\package "envtest" {
        \\    files "usr/bin/*"
        \\}
    ;

    var request = BuildRequest.init();
    request.recipe_text = kdl_text;

    var state = BuildExecutionState.init(test_env.ctx.allocator, &test_env.ctx, request);
    defer state.deinit();

    var parsed = try loadRecipe(&state);
    defer parsed.deinit();

    var workspace_stage = try createWorkspace(&state, &parsed);
    defer workspace_stage.deinit();

    const env_map = try prepareEnvironment(&state, &parsed, &workspace_stage.workspace);

    try std.testing.expect(state.host_env != null);
    try std.testing.expect(state.pkg_install_dir != null);

    const build_dir_val = env_map.get("MERE_BUILD_DIR");
    try std.testing.expect(build_dir_val != null);
    try std.testing.expectEqualStrings(workspace_stage.workspace.src_dir, build_dir_val.?);

    const sources_dir_val = env_map.get("MERE_SOURCES_DIR");
    try std.testing.expect(sources_dir_val != null);
    try std.testing.expectEqualStrings(workspace_stage.workspace.sources_dir, sources_dir_val.?);

    const mere_destdir_val = env_map.get("MERE_DESTDIR");
    try std.testing.expect(mere_destdir_val != null);
    try std.testing.expectEqualStrings(workspace_stage.workspace.destdir, mere_destdir_val.?);

    const destdir_val = env_map.get("DESTDIR");
    try std.testing.expect(destdir_val != null);
    try std.testing.expectEqualStrings(workspace_stage.workspace.destdir, destdir_val.?);

    const expected_pkg_dir = try std.fs.path.join(test_env.ctx.allocator, &.{ workspace_stage.workspace.recipe_root, "pkg", "install" });
    defer test_env.ctx.allocator.free(expected_pkg_dir);

    try std.testing.expectEqualStrings(expected_pkg_dir, state.pkg_install_dir.?);
}

test "prepareEnvironment respects overridden src working dir" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const kdl_text =
        \\recipe {
        \\    name "customsrc"
        \\    version "1.0"
        \\    release 1
        \\    archs "x86_64" "aarch64"
        \\}
        \\build {
        \\    script "true"
        \\}
        \\package "customsrc" {
        \\    files "usr/bin/*"
        \\}
    ;

    var request = BuildRequest.init();
    request.recipe_text = kdl_text;

    var state = BuildExecutionState.init(test_env.ctx.allocator, &test_env.ctx, request);
    defer state.deinit();

    var parsed = try loadRecipe(&state);
    defer parsed.deinit();

    var workspace_stage = try createWorkspace(&state, &parsed);
    defer workspace_stage.deinit();

    const custom_src = try test_env.ctx.allocator.dupe(u8, "/tmp/custom/src");
    state.src_working_dir_buffer = custom_src;
    state.src_working_dir = custom_src;

    const env_map = try prepareEnvironment(&state, &parsed, &workspace_stage.workspace);

    const build_dir_val2 = env_map.get("MERE_BUILD_DIR");
    try std.testing.expect(build_dir_val2 != null);
    try std.testing.expectEqualStrings(custom_src, build_dir_val2.?);
}

test "installDependencies no-ops when recipe has no dependencies" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const kdl_text =
        \\recipe {
        \\    name "nodeps"
        \\    version "1.0"
        \\    release 1
        \\    archs "x86_64" "aarch64"
        \\}
        \\build {
        \\    script "true"
        \\}
        \\package "nodeps" {
        \\    files "usr/bin/*"
        \\}
    ;

    var request = BuildRequest.init();
    request.recipe_text = kdl_text;

    var state = BuildExecutionState.init(test_env.ctx.allocator, &test_env.ctx, request);
    defer state.deinit();

    var parsed = try loadRecipe(&state);
    defer parsed.deinit();

    try installDependencies(&state, &parsed);
}

test "installDependencies errors when download client missing" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const kdl_text =
        \\recipe {
        \\    name "missingclient"
        \\    version "1.0"
        \\    release 1
        \\    archs "x86_64" "aarch64"
        \\    depends "dep-a"
        \\}
        \\build {
        \\    script "true"
        \\}
        \\package "missingclient" {
        \\    files "usr/bin/*"
        \\}
    ;

    var request = BuildRequest.init();
    request.recipe_text = kdl_text;

    var state = BuildExecutionState.init(test_env.ctx.allocator, &test_env.ctx, request);
    defer state.deinit();

    var parsed = try loadRecipe(&state);
    defer parsed.deinit();

    const err = installDependencies(&state, &parsed) catch |e| {
        try std.testing.expectEqual(BuildError.InvalidInput, e);
        return;
    };
    _ = err;
    try std.testing.expect(false);
}

test "emitPackageMetadataReport logs dependencies and provisions" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    var capture = CaptureEmitter.init(test_env.ctx.allocator);
    defer capture.deinit();
    test_env.ctx.setEmitter(&capture.emitter);

    const staging_dir = try std.fs.path.join(test_env.ctx.allocator, &.{ test_env.path, "report-staging" });
    defer test_env.ctx.allocator.free(staging_dir);
    var staging_dir_handle = try path_mod.makePathAndOpenDir(staging_dir);
    staging_dir_handle.close(path_mod.currentIo());

    var pkg_meta = meta.Data.init(test_env.ctx.allocator);
    defer pkg_meta.deinit();
    try pkg_meta.addDependency(.elf_needed, "libc.so.6");
    try pkg_meta.addProvision(.bin, "report-tool");
    try meta.writeFile(&test_env.ctx, staging_dir, &pkg_meta);

    emitPackageMetadataReport(&test_env.ctx, "report-pkg", 2, staging_dir);

    try std.testing.expect(capture.contains("report report-pkg: files=2 deps=1 provides=1"));
    try std.testing.expect(capture.contains("dep elf-needed: libc.so.6"));
    try std.testing.expect(capture.contains("provide bin: report-tool"));
}

test "finalizeResult assembles success BuildResult" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }
    var capture = CaptureEmitter.init(test_env.ctx.allocator);
    defer capture.deinit();
    test_env.ctx.setEmitter(&capture.emitter);

    const kdl_text =
        \\recipe {
        \\    name "finalize"
        \\    version "1.0"
        \\    release 1
        \\    archs "x86_64" "aarch64"
        \\}
        \\build {
        \\    script "true"
        \\}
        \\package "finalize" {
        \\    files "usr/bin/*"
        \\}
    ;

    var request = BuildRequest.init();
    request.recipe_text = kdl_text;

    var state = BuildExecutionState.init(test_env.ctx.allocator, &test_env.ctx, request);
    defer state.deinit();

    var parsed = try loadRecipe(&state);
    defer parsed.deinit();

    var workspace_stage = try createWorkspace(&state, &parsed);
    defer workspace_stage.deinit();
    const workspace = workspace_stage.workspace;

    const workspace_archive_path = try std.fs.path.join(test_env.ctx.allocator, &.{ workspace.recipe_root, "pkg", "finalize.pkg.tar.zst" });
    defer test_env.ctx.allocator.free(workspace_archive_path);
    {
        var f = try path_mod.makePathAndOpenFile(workspace_archive_path);
        defer f.close(path_mod.currentIo());
        try f.writeStreamingAll(path_mod.currentIo(), "pkg");
    }

    const outputs_root = try buildOutputsRoot(&test_env.ctx);
    defer test_env.ctx.allocator.free(outputs_root);
    const host_arch = @tagName(@import("builtin").cpu.arch);
    const expected_subdir = try test_env.ctx.allocator.print("finalize-1.0-1-{s}", .{host_arch});
    defer test_env.ctx.allocator.free(expected_subdir);
    const expected_path = try std.fs.path.join(test_env.ctx.allocator, &.{ outputs_root, expected_subdir, "finalize.pkg.tar.zst" });
    defer test_env.ctx.allocator.free(expected_path);

    const dup_path = try state.allocator.dupe(u8, workspace_archive_path);
    try state.packaged_archives.append(state.allocator, dup_path);

    const log_path = try buildLogPath(test_env.ctx.allocator, workspace.recipe_root);
    defer test_env.ctx.allocator.free(log_path);
    {
        const file = try std.Io.Dir.createFileAbsolute(path_mod.currentIo(), log_path, .{ .truncate = true });
        defer file.close(path_mod.currentIo());
        try file.writeStreamingAll(path_mod.currentIo(), "build log");
    }

    const report_path = try buildReportPath(test_env.ctx.allocator, workspace.recipe_root);
    defer test_env.ctx.allocator.free(report_path);
    {
        const file = try std.Io.Dir.createFileAbsolute(path_mod.currentIo(), report_path, .{ .truncate = true });
        defer file.close(path_mod.currentIo());
        try file.writeStreamingAll(path_mod.currentIo(), "build-report");
    }

    var result = try finalizeResult(&state, &workspace, &parsed);
    defer result.deinit();

    try std.testing.expectEqual(BuildStatus.success, result.status);
    try std.testing.expectEqual(@as(usize, 1), result.packages_created.items.len);
    try std.testing.expectEqualStrings(expected_path, result.packages_created.items[0]);
    try std.testing.expectEqual(@as(usize, 0), state.packaged_archives.items.len);
    try std.testing.expectEqual(@as(usize, 1), state.progress_recorder.completed_steps);
    try std.Io.Dir.accessAbsolute(path_mod.currentIo(), expected_path, .{});
    try std.Io.Dir.accessAbsolute(path_mod.currentIo(), workspace.recipe_root, .{});
    try std.testing.expect(capture.contains("workspace: "));
    try std.testing.expect(capture.contains("build log: "));
    try std.testing.expect(capture.contains("build report: "));
}

test "clearBuildOutputs removes exported package files" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const outputs_root = try buildOutputsRoot(&test_env.ctx);
    defer test_env.ctx.allocator.free(outputs_root);

    // Create a per-build subdir with a package file
    const subdir = try std.fs.path.join(test_env.ctx.allocator, &.{ outputs_root, "foo-1.0-1-x86_64" });
    defer test_env.ctx.allocator.free(subdir);
    var subdir_handle = try path_mod.makePathAndOpenDir(subdir);
    subdir_handle.close(path_mod.currentIo());

    const pkg_path = try std.fs.path.join(test_env.ctx.allocator, &.{ subdir, "cleanup.pkg.tar.zst" });
    defer test_env.ctx.allocator.free(pkg_path);
    {
        var f = try path_mod.makePathAndOpenFile(pkg_path);
        defer f.close(path_mod.currentIo());
        try f.writeStreamingAll(path_mod.currentIo(), "pkg");
    }

    const removed = try clearBuildOutputs(&test_env.ctx);
    try std.testing.expectEqual(@as(usize, 1), removed);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.accessAbsolute(path_mod.currentIo(), subdir, .{}));
}

test "collectBuildOutputPackageArchives returns sorted package outputs" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const outputs_dir = try buildOutputsRoot(&test_env.ctx);
    defer test_env.ctx.allocator.free(outputs_dir);

    // Create a per-build subdir with package files
    const subdir = try std.fs.path.join(test_env.ctx.allocator, &.{ outputs_dir, "test-1.0-1-x86_64" });
    defer test_env.ctx.allocator.free(subdir);
    var subdir_handle = try path_mod.makePathAndOpenDir(subdir);
    subdir_handle.close(path_mod.currentIo());

    const pkg_b = try std.fs.path.join(test_env.ctx.allocator, &.{ subdir, "b.pkg.tar.zst" });
    defer test_env.ctx.allocator.free(pkg_b);
    try std.Io.Dir.cwd().writeFile(path_mod.currentIo(), .{ .sub_path = pkg_b, .data = "b" });

    const note = try std.fs.path.join(test_env.ctx.allocator, &.{ subdir, "note.txt" });
    defer test_env.ctx.allocator.free(note);
    try std.Io.Dir.cwd().writeFile(path_mod.currentIo(), .{ .sub_path = note, .data = "note" });

    const pkg_a = try std.fs.path.join(test_env.ctx.allocator, &.{ subdir, "a.pkg.tar.zst" });
    defer test_env.ctx.allocator.free(pkg_a);
    try std.Io.Dir.cwd().writeFile(path_mod.currentIo(), .{ .sub_path = pkg_a, .data = "a" });

    var package_paths: std.ArrayList([]const u8) = .empty;
    defer {
        for (package_paths.items) |pkg_path| test_env.ctx.allocator.free(pkg_path);
        package_paths.deinit(test_env.ctx.allocator);
    }

    try collectBuildOutputPackageArchives(&test_env.ctx, &package_paths);

    try std.testing.expectEqual(@as(usize, 2), package_paths.items.len);
    try std.testing.expectStringEndsWith(package_paths.items[0], "a.pkg.tar.zst");
    try std.testing.expectStringEndsWith(package_paths.items[1], "b.pkg.tar.zst");
}

test "collectBuildOutputPackageArchives fails on an output directory it cannot read" {
    if (std.os.linux.geteuid() == 0) return error.SkipZigTest;
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }
    const ctx = &test_env.ctx;
    const io = path_mod.currentIo();

    var package_paths: std.ArrayList([]const u8) = .empty;
    defer {
        for (package_paths.items) |pkg_path| ctx.allocator.free(pkg_path);
        package_paths.deinit(ctx.allocator);
    }
    const outputs_dir = try buildOutputsRoot(ctx);
    defer ctx.allocator.free(outputs_dir);
    try std.testing.expectError(error.InvalidInput, collectBuildOutputPackageArchives(ctx, &package_paths));
    try errors.expectExplained(ctx, error.InvalidInput, .{ .subject = outputs_dir, .details = "there are no build outputs" });

    const readable = try std.fs.path.join(ctx.allocator, &.{ outputs_dir, "a-1.0-1-x86_64" });
    defer ctx.allocator.free(readable);
    var readable_dir = try path_mod.makePathAndOpenDir(readable);
    defer readable_dir.close(io);
    ctx.resetDiagnostics();
    try std.testing.expectError(error.InvalidInput, collectBuildOutputPackageArchives(ctx, &package_paths));
    try errors.expectExplained(ctx, error.InvalidInput, .{ .subject = outputs_dir, .details = "there are no build outputs" });
    try readable_dir.writeFile(io, .{ .sub_path = "a.pkg.tar.zst", .data = "a" });

    const locked = try std.fs.path.join(ctx.allocator, &.{ outputs_dir, "b-1.0-1-x86_64" });
    defer ctx.allocator.free(locked);
    var created = try path_mod.makePathAndOpenDir(locked);
    created.close(io);
    var locked_dir = try std.Io.Dir.openDirAbsolute(io, locked, .{ .iterate = true });
    defer locked_dir.close(io);
    try locked_dir.setPermissions(io, .fromMode(0));
    defer locked_dir.setPermissions(io, .fromMode(0o755)) catch |err| std.debug.panic("failed to unlock the directory: {s}", .{@errorName(err)});

    try std.testing.expectError(error.PermissionDenied, collectBuildOutputPackageArchives(ctx, &package_paths));
    try errors.expectExplained(ctx, error.PermissionDenied, .{ .subject = locked, .details = "no permission to read the build outputs" });
}

test "ScriptOutputCapture goes on without a log it cannot create" {
    const th = @import("test_helpers.zig");
    var ctx = mere.Context.init(std.testing.allocator, "/test");
    defer ctx.deinit();
    ctx.verbose = true;
    var probe: th.LogProbe = .{ .needle = "creating the build log" };
    ctx.setEmitter(&probe.emitter);

    var output = ScriptOutputCapture.init(&ctx, "/nonexistent-dir/build.log");
    defer output.deinit();
    try std.testing.expect(output.log_file == null);
    try std.testing.expectEqual(@as(usize, 1), probe.seen);
}

test "finalizeResult reports partial failure and fires progress callback" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const kdl_text =
        \\recipe {
        \\    name "finalize-partial"
        \\    version "1.0"
        \\    release 1
        \\    archs "x86_64" "aarch64"
        \\}
        \\build {
        \\    script "true"
        \\}
        \\package "finalize-partial" {
        \\    files "usr/bin/*"
        \\}
    ;

    var request = BuildRequest.init();
    request.recipe_text = kdl_text;

    var state = BuildExecutionState.init(test_env.ctx.allocator, &test_env.ctx, request);
    defer state.deinit();

    var parsed = try loadRecipe(&state);
    defer parsed.deinit();

    var workspace_stage = try createWorkspace(&state, &parsed);
    defer workspace_stage.deinit();
    const workspace = workspace_stage.workspace;

    const expected_path = try std.fs.path.join(test_env.ctx.allocator, &.{ workspace.recipe_root, "pkg", "finalize-partial.pkg.tar.zst" });
    defer test_env.ctx.allocator.free(expected_path);
    {
        var f = try path_mod.makePathAndOpenFile(expected_path);
        defer f.close(path_mod.currentIo());
        try f.writeStreamingAll(path_mod.currentIo(), "pkg");
    }
    const dup_path = try state.allocator.dupe(u8, expected_path);
    try state.packaged_archives.append(state.allocator, dup_path);

    state.split_staging_errors_encountered = true;

    var recorder = ProgressRecorder{ .completed_steps = 0 };
    var progress_cb = ProgressCallback{ .on_step = &progress_on_step, .userdata = &recorder };
    state.progress_cb = &progress_cb;

    var result = try finalizeResult(&state, &workspace, &parsed);
    defer result.deinit();

    try std.testing.expectEqual(BuildStatus.partial_failure, result.status);
    try std.testing.expectEqual(@as(usize, 1), state.progress_recorder.completed_steps);
    try std.testing.expectEqual(@as(usize, 1), recorder.completed_steps);
    try std.testing.expectEqualStrings(expected_path, result.packages_created.items[0]);
    try std.Io.Dir.accessAbsolute(path_mod.currentIo(), workspace.recipe_root, .{});
}

test "envMapToCArray formats key-value entries" {
    const allocator = std.testing.allocator;
    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();

    try env.put("FOO", "bar");
    try env.put("HOME", "/tmp/home");

    const envp = try envMapToCArray(allocator, &env);
    defer freeCEnvArray(allocator, envp);

    try std.testing.expectEqual(@as(usize, 2), envp.len);

    var found_foo = false;
    var found_home = false;
    for (envp) |entry| {
        const s = std.mem.span(entry);
        if (std.mem.eql(u8, s, "FOO=bar")) found_foo = true;
        if (std.mem.eql(u8, s, "HOME=/tmp/home")) found_home = true;
    }
    try std.testing.expect(found_foo);
    try std.testing.expect(found_home);
}

test "build step emit helpers publish expected events" {
    var ctx = mere.Context.init(std.testing.allocator, "/tmp");
    defer ctx.deinit();

    const StepCaptureEmitter = struct {
        emitter: ui.Emitter,
        allocator: std.mem.Allocator,
        events: std.ArrayList(ui.Event),

        fn init(allocator: std.mem.Allocator) @This() {
            var self = @This(){
                .emitter = undefined,
                .allocator = allocator,
                .events = .empty,
            };
            self.emitter = .{ .emitFn = onEmit };
            return self;
        }

        fn deinit(self: *@This()) void {
            self.events.deinit(self.allocator);
        }

        fn onEmit(emitter_inner: *ui.Emitter, event: ui.Event) void {
            const self: *@This() = @fieldParentPtr("emitter", emitter_inner);
            self.events.append(self.allocator, event) catch {};
        }
    };

    var capture = StepCaptureEmitter.init(std.testing.allocator);
    defer capture.deinit();
    ctx.setEmitter(&capture.emitter);

    emitBuildStepStart(&ctx, "stage packages", false);
    emitBuildStepSuccess(&ctx, "stage packages");

    try std.testing.expectEqual(@as(usize, 2), capture.events.items.len);
    try std.testing.expectEqual(ui.EventKind.step_start, capture.events.items[0].kind);
    try std.testing.expectEqual(ui.Phase.build, capture.events.items[0].phase.?);
    try std.testing.expectEqualStrings("stage packages", capture.events.items[0].message.?);
    try std.testing.expectEqual(ui.EventKind.step_end, capture.events.items[1].kind);
    try std.testing.expect(capture.events.items[1].data.step_end.status_ok);
}

test "emitBuildStepFailure emits only step_end failure" {
    var ctx = mere.Context.init(std.testing.allocator, "/tmp");
    defer ctx.deinit();

    const FailureCaptureEmitter = struct {
        emitter: ui.Emitter,
        allocator: std.mem.Allocator,
        events: std.ArrayList(ui.Event),

        fn init(allocator: std.mem.Allocator) @This() {
            var self = @This(){
                .emitter = undefined,
                .allocator = allocator,
                .events = .empty,
            };
            self.emitter = .{ .emitFn = onEmit };
            return self;
        }

        fn deinit(self: *@This()) void {
            self.events.deinit(self.allocator);
        }

        fn onEmit(emitter_inner: *ui.Emitter, event: ui.Event) void {
            const self: *@This() = @fieldParentPtr("emitter", emitter_inner);
            self.events.append(self.allocator, event) catch {};
        }
    };

    var capture = FailureCaptureEmitter.init(std.testing.allocator);
    defer capture.deinit();
    ctx.setEmitter(&capture.emitter);

    emitBuildStepFailure(&ctx, "package artifacts");

    try std.testing.expectEqual(@as(usize, 1), capture.events.items.len);
    try std.testing.expectEqual(ui.EventKind.step_end, capture.events.items[0].kind);
    try std.testing.expect(!capture.events.items[0].data.step_end.status_ok);
    try std.testing.expectEqual(ui.Severity.err, capture.events.items[0].severity);
}

test "emitSplitStagingReport logs conflicts and unassigned files" {
    const th = @import("test_helpers.zig");

    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    var capture = CaptureEmitter.init(test_env.ctx.allocator);
    defer capture.deinit();
    test_env.ctx.setEmitter(&capture.emitter);

    const kdl_text =
        \\recipe {
        \\    name "split"
        \\    version "1.0"
        \\    release 1
        \\    archs "x86_64" "aarch64"
        \\}
        \\build { script "true" }
        \\package "split-a" { files "usr/bin/*" }
        \\package "split-b" { files "usr/bin/*" }
    ;

    var parsed = try recipe.parse(&test_env.ctx, kdl_text);
    defer parsed.deinit();

    const workspace_destdir = try std.fs.path.join(test_env.ctx.allocator, &.{ test_env.path, "split-dest" });
    defer test_env.ctx.allocator.free(workspace_destdir);
    var workspace_destdir_handle = try path_mod.makePathAndOpenDir(workspace_destdir);
    workspace_destdir_handle.close(path_mod.currentIo());

    const shared_file = try std.fs.path.join(test_env.ctx.allocator, &.{ workspace_destdir, "usr", "bin", "shared" });
    defer test_env.ctx.allocator.free(shared_file);
    var shared_parent_handle = try path_mod.makePathAndOpenDir(std.fs.path.dirname(shared_file) orelse workspace_destdir);
    shared_parent_handle.close(path_mod.currentIo());
    var sf = try std.Io.Dir.createFileAbsolute(path_mod.currentIo(), shared_file, .{});
    defer sf.close(path_mod.currentIo());
    try sf.writeStreamingAll(path_mod.currentIo(), "shared");

    const orphan_file = try std.fs.path.join(test_env.ctx.allocator, &.{ workspace_destdir, "usr", "bin", "orphan" });
    defer test_env.ctx.allocator.free(orphan_file);
    var of = try std.Io.Dir.createFileAbsolute(path_mod.currentIo(), orphan_file, .{});
    defer of.close(path_mod.currentIo());
    try of.writeStreamingAll(path_mod.currentIo(), "orphan");

    var staged_packages: std.ArrayList(StagedPackage) = .empty;
    defer {
        split_staging_stage.clearStagedPackages(test_env.ctx.allocator, &staged_packages);
        staged_packages.deinit(test_env.ctx.allocator);
    }

    const copied_a = try test_env.ctx.allocator.alloc([]const u8, 1);
    copied_a[0] = try test_env.ctx.allocator.dupe(u8, "usr/bin/shared");
    const staging_a = try test_env.ctx.allocator.dupe(u8, "staging-a");
    try staged_packages.append(test_env.ctx.allocator, .{
        .pkg_index = 0,
        .staging_dir = staging_a,
        .copied_files = copied_a,
    });

    const copied_b = try test_env.ctx.allocator.alloc([]const u8, 1);
    copied_b[0] = try test_env.ctx.allocator.dupe(u8, "usr/bin/shared");
    const staging_b = try test_env.ctx.allocator.dupe(u8, "staging-b");
    try staged_packages.append(test_env.ctx.allocator, .{
        .pkg_index = 1,
        .staging_dir = staging_b,
        .copied_files = copied_b,
    });

    var report = try collectSplitStagingReport(&test_env.ctx, staged_packages.items, workspace_destdir);
    defer report.deinit(test_env.ctx.allocator);

    emitSplitStagingReport(&test_env.ctx, &parsed, &report);

    const workspace_root = try std.fs.path.join(test_env.ctx.allocator, &.{ test_env.path, "split-workspace" });
    defer test_env.ctx.allocator.free(workspace_root);
    var workspace_root_handle = try path_mod.makePathAndOpenDir(workspace_root);
    workspace_root_handle.close(path_mod.currentIo());

    var workspace = workspace_manager.Workspace{
        .recipe_root = try test_env.ctx.allocator.dupe(u8, workspace_root),
        .sources_dir = try test_env.ctx.allocator.dupe(u8, workspace_root),
        .src_dir = try test_env.ctx.allocator.dupe(u8, workspace_root),
        .destdir = try test_env.ctx.allocator.dupe(u8, workspace_destdir),
        .profile_dir = try test_env.ctx.allocator.dupe(u8, workspace_root),
        .tmp_dir = try test_env.ctx.allocator.dupe(u8, workspace_root),
        .allocator = test_env.ctx.allocator,
    };
    defer workspace.deinit();

    try writeBuildReport(test_env.ctx.allocator, &parsed, &workspace, &report);

    const report_path = try buildReportPath(test_env.ctx.allocator, workspace.recipe_root);
    defer test_env.ctx.allocator.free(report_path);
    const report_text = try std.Io.Dir.readFileAlloc(std.Io.Dir.cwd(), path_mod.currentIo(), report_path, test_env.ctx.allocator, .limited(128 * 1024));
    defer test_env.ctx.allocator.free(report_text);

    try std.testing.expect(capture.contains("split report: assigned=2 unique=1 conflicts=1 unassigned=1"));
    try std.testing.expect(capture.contains("conflict: usr/bin/shared in split-a and split-b"));
    try std.testing.expect(capture.contains("unassigned: usr/bin/orphan"));
    try std.testing.expect(std.mem.containsAtLeast(u8, report_text, 1, "split-staging assigned=2 unique=1 conflicts=1 unassigned=1"));
    try std.testing.expect(std.mem.containsAtLeast(u8, report_text, 1, "conflict path=\"usr/bin/shared\" first-package=\"split-a\" second-package=\"split-b\""));
    try std.testing.expect(std.mem.containsAtLeast(u8, report_text, 1, "unassigned \"usr/bin/orphan\""));
}

fn executeBuildPlanWithTestRunner(
    ctx: *mere.Context,
    request: BuildRequest,
) !BuildResult {
    const th = @import("test_helpers.zig");

    var plan = try planBuild(ctx, request);
    errdefer plan.deinit();
    plan.state.namespace_runner = &th.hostNamespaceRunner;

    const result = try plan.execute();
    plan.deinit();
    return result;
}

fn failingNamespaceRunner(ctx: *mere.Context, mode: namespace.EnvMode, opts: namespace.EnvOptions) anyerror!u8 {
    _ = ctx;
    _ = mode;
    _ = opts;
    return error.MknodError;
}

test "runOneNamespacePhase includes the specific namespace error name in its diagnostic message" {
    // Regression: the diagnostic message set on a namespace_runner failure used to be a
    // static "failed to fork and enter env" regardless of which of namespace.EnvError's ~20
    // variants actually occurred, making it impossible for an operator to tell uid-map
    // failure, overlayfs unavailable, disabled user namespaces, etc. apart from the message
    // alone.
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }
    var repo_setup = try th.setupBusyboxRepo(test_env);
    defer repo_setup.deinit();

    const kdl_text =
        \\recipe {
        \\    name "ns-error-detail"
        \\    version "1.0"
        \\    release 1
        \\    depends "busybox"
        \\    archs "x86_64" "aarch64"
        \\}
        \\build {
        \\    script "true"
        \\}
        \\install {
        \\    script "mkdir -p $DESTDIR"
        \\}
        \\package "ns-error-detail" {
        \\    files "*"
        \\}
    ;

    var dummy = th.DummyClient.init(test_env.ctx.allocator);
    defer dummy.deinit();
    var vt: download.TransferClient.VTable = .{ .download_file = th.dummy_download_file };
    const client = download.TransferClient{ .ptr = @ptrCast(&dummy), .vtable = &vt };

    const request = try makeHermeticTestBuildRequest(test_env, kdl_text, client);
    defer test_env.ctx.allocator.free(request.cache_dir.?);

    var plan = try planBuild(&test_env.ctx, request);
    defer plan.deinit();
    plan.state.namespace_runner = &failingNamespaceRunner;

    try std.testing.expectError(BuildError.PhaseExecutionFailed, plan.execute());

    const diag = test_env.ctx.getDiagnosticContext();
    try std.testing.expect(std.mem.indexOf(u8, diag.details.?, "MknodError") != null);
}

var recorded_no_network: ?bool = null;

fn recordingNamespaceRunner(ctx: *mere.Context, mode: namespace.EnvMode, opts: namespace.EnvOptions) anyerror!u8 {
    recorded_no_network = opts.no_network;
    return @import("test_helpers.zig").hostNamespaceRunner(ctx, mode, opts);
}

fn expectPhaseNoNetwork(recipe_text: []const u8, request_no_network: bool, expected: bool) !void {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }
    var repo_setup = try th.setupBusyboxRepo(test_env);
    defer repo_setup.deinit();

    var dummy = th.DummyClient.init(test_env.ctx.allocator);
    defer dummy.deinit();
    var vt: download.TransferClient.VTable = .{ .download_file = th.dummy_download_file };
    const client = download.TransferClient{ .ptr = @ptrCast(&dummy), .vtable = &vt };

    var request = try makeHermeticTestBuildRequest(test_env, recipe_text, client);
    defer test_env.ctx.allocator.free(request.cache_dir.?);
    request.cache = false;
    request.no_network = request_no_network;

    recorded_no_network = null;
    var plan = try planBuild(&test_env.ctx, request);
    defer plan.deinit();
    plan.state.namespace_runner = &recordingNamespaceRunner;
    var result = try plan.execute();
    defer result.deinit();

    try std.testing.expectEqual(@as(?bool, expected), recorded_no_network);
}

fn failingRecordingNamespaceRunner(_: *mere.Context, _: namespace.EnvMode, opts: namespace.EnvOptions) anyerror!u8 {
    recorded_no_network = opts.no_network;
    return 1;
}

fn expectNetworkHint(recipe_text: []const u8, request_no_network: bool, expect_hint: bool) !void {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }
    var repo_setup = try th.setupBusyboxRepo(test_env);
    defer repo_setup.deinit();

    var dummy = th.DummyClient.init(test_env.ctx.allocator);
    defer dummy.deinit();
    var vt: download.TransferClient.VTable = .{ .download_file = th.dummy_download_file };
    const client = download.TransferClient{ .ptr = @ptrCast(&dummy), .vtable = &vt };

    var request = try makeHermeticTestBuildRequest(test_env, recipe_text, client);
    defer test_env.ctx.allocator.free(request.cache_dir.?);
    request.cache = false;
    request.no_network = request_no_network;

    var capture = CaptureEmitter.init(test_env.ctx.allocator);
    defer capture.deinit();
    test_env.ctx.setEmitter(&capture.emitter);

    var plan = try planBuild(&test_env.ctx, request);
    defer plan.deinit();
    plan.state.namespace_runner = &failingRecordingNamespaceRunner;
    try std.testing.expectError(BuildError.PhaseExecutionFailed, plan.execute());

    try std.testing.expectEqual(expect_hint, capture.contains("set needs-network true"));
}

test "a failed phase hints at needs-network only when it ran without network" {
    const recipe_text = no_network_recipe_head ++ "\n" ++ no_network_recipe_tail;
    try expectNetworkHint(recipe_text, true, true);
    try expectNetworkHint(recipe_text, false, false);
    try expectNetworkHint(no_network_recipe_head ++ "\n    needs-network true\n" ++ no_network_recipe_tail, true, false);
}

const no_network_recipe_head =
    \\recipe {
    \\    name "net-policy"
    \\    version "1.0"
    \\    release 1
    \\    depends "busybox"
    \\    archs "x86_64" "aarch64"
;

const no_network_recipe_tail =
    \\}
    \\build {
    \\    script "mkdir -p dummy && printf built > dummy/hello.txt"
    \\}
    \\install {
    \\    script "mkdir -p $DESTDIR/dummy && cp dummy/hello.txt $DESTDIR/dummy/"
    \\}
    \\package "net-policy" {
    \\    files "dummy/hello.txt"
    \\}
;

test "build phases run without network only when requested and not declared" {
    // Not requested: network stays available whatever the recipe says.
    try expectPhaseNoNetwork(no_network_recipe_head ++ "\n" ++ no_network_recipe_tail, false, false);
    // Requested and not declared: the phase is denied the network.
    try expectPhaseNoNetwork(no_network_recipe_head ++ "\n" ++ no_network_recipe_tail, true, true);
    // Requested but the recipe declares needs-network: the declaration wins.
    try expectPhaseNoNetwork(no_network_recipe_head ++ "\n    needs-network true\n" ++ no_network_recipe_tail, true, false);
}

fn makeHermeticTestBuildRequest(
    test_env: *@import("test_helpers.zig").TestEnv,
    recipe_text: []const u8,
    client: download.TransferClient,
) !BuildRequest {
    var request = BuildRequest.init();
    request.recipe_text = recipe_text;
    request.recipe_dir = test_env.path;
    request.download_client = client;
    request.cache_dir = try std.fs.path.join(test_env.ctx.allocator, &.{ test_env.path, "source-cache" });
    return request;
}

fn expectAllPathsWithinRoot(root: []const u8, paths: []const []const u8) !void {
    for (paths) |path_item| {
        try std.testing.expect(std.mem.startsWith(u8, path_item, root));
    }
}

test "executeBuild restores profile phases split staging and package archive on unchanged rebuild" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }
    var repo_setup = try th.setupBusyboxRepo(test_env);
    defer repo_setup.deinit();

    const kdl_text =
        \\recipe {
        \\    name "cache-hit"
        \\    version "1.0"
        \\    release 1
        \\    depends "busybox"
        \\    archs "x86_64" "aarch64"
        \\}
        \\build {
        \\    script "mkdir -p dummy && printf built > dummy/hello.txt"
        \\}
        \\check {
        \\    script "test -f dummy/hello.txt"
        \\}
        \\install {
        \\    script "mkdir -p $DESTDIR/dummy && cp dummy/hello.txt $DESTDIR/dummy/"
        \\}
        \\package "cache-hit" {
        \\    files "dummy/hello.txt"
        \\}
    ;

    var dummy = th.DummyClient.init(test_env.ctx.allocator);
    defer dummy.deinit();
    var vt: download.TransferClient.VTable = .{ .download_file = th.dummy_download_file };
    const client = download.TransferClient{ .ptr = @ptrCast(&dummy), .vtable = &vt };

    var warm_capture = CaptureEmitter.init(test_env.ctx.allocator);
    defer warm_capture.deinit();
    test_env.ctx.setEmitter(&warm_capture.emitter);
    {
        const request = try makeHermeticTestBuildRequest(test_env, kdl_text, client);
        defer test_env.ctx.allocator.free(request.cache_dir.?);
        var result = try executeBuildPlanWithTestRunner(&test_env.ctx, request);
        defer result.deinit();
        try std.testing.expectEqual(BuildStatus.success, result.status);
        try expectAllPathsWithinRoot(test_env.path, result.packages_created.items);
    }

    var hit_capture = CaptureEmitter.init(test_env.ctx.allocator);
    defer hit_capture.deinit();
    test_env.ctx.setEmitter(&hit_capture.emitter);
    {
        const request = try makeHermeticTestBuildRequest(test_env, kdl_text, client);
        defer test_env.ctx.allocator.free(request.cache_dir.?);
        var result = try executeBuildPlanWithTestRunner(&test_env.ctx, request);
        defer result.deinit();
        try std.testing.expectEqual(BuildStatus.success, result.status);
        try expectAllPathsWithinRoot(test_env.path, result.packages_created.items);
    }

    try std.testing.expect(hit_capture.contains("dependency profile restored from cache"));
    try std.testing.expect(hit_capture.contains("phase restored from cache: build"));
    try std.testing.expect(hit_capture.contains("phase restored from cache: check"));
    try std.testing.expect(hit_capture.contains("phase restored from cache: install"));
    try std.testing.expect(hit_capture.contains("split staging restored from cache"));
    try std.testing.expect(hit_capture.contains("packaged from cache:"));
}

var split_partial_test_fail_pkg_b = false;

fn stagePackageFilesFailingPkgBWhenToggled(ctx: *mere.Context, config: package_staging.PackageStagingConfig) anyerror!package_staging.PackageStagingResult {
    if (split_partial_test_fail_pkg_b and std.mem.endsWith(u8, config.destination, "pkg-b")) {
        return ctx.fail(error.InvalidInput, config.destination, "synthetic staging failure injected by test");
    }
    return package_staging.stagePackageFiles(ctx, config);
}

test "restoreOrStageSplitPackages does not cache a partial result under ContinueOnError" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const kdl_text =
        \\recipe {
        \\    name "split-partial"
        \\    version "1.0"
        \\    release 1
        \\    archs "x86_64" "aarch64"
        \\}
        \\build { script "true" }
        \\package "pkg-a" { files "usr/bin/a" }
        \\package "pkg-b" { files "usr/bin/b" }
    ;
    var parsed = try recipe.parse(&test_env.ctx, kdl_text);
    defer parsed.deinit();

    const workspace_root = try std.fs.path.join(test_env.ctx.allocator, &.{ test_env.path, "workspace-split-partial" });
    const destdir = try std.fs.path.join(test_env.ctx.allocator, &.{ workspace_root, "destdir" });
    const workspace = workspace_manager.Workspace{
        .recipe_root = workspace_root,
        .sources_dir = try std.fs.path.join(test_env.ctx.allocator, &.{ workspace_root, "sources" }),
        .src_dir = try std.fs.path.join(test_env.ctx.allocator, &.{ workspace_root, "src" }),
        .destdir = destdir,
        .profile_dir = try std.fs.path.join(test_env.ctx.allocator, &.{ workspace_root, "profile" }),
        .tmp_dir = try std.fs.path.join(test_env.ctx.allocator, &.{ workspace_root, "tmp" }),
        .allocator = test_env.ctx.allocator,
    };
    defer workspace.deinit();

    // Both packages' files exist from the start and destdir's content never
    // changes across the two calls below, so the split-stage cache key is
    // identical both times — mirroring a real "unchanged rebuild".
    const bin_dir = try std.fs.path.join(test_env.ctx.allocator, &.{ destdir, "usr", "bin" });
    defer test_env.ctx.allocator.free(bin_dir);
    var bin_dir_handle = try path_mod.makePathAndOpenDir(bin_dir);
    bin_dir_handle.close(path_mod.currentIo());

    for ([_][]const u8{ "a", "b" }) |name| {
        const file_path = try std.fs.path.join(test_env.ctx.allocator, &.{ bin_dir, name });
        defer test_env.ctx.allocator.free(file_path);
        var f = try std.Io.Dir.createFileAbsolute(path_mod.currentIo(), file_path, .{});
        f.close(path_mod.currentIo());
    }

    var request = BuildRequest.init();
    request.recipe_dir = workspace_root;
    request.failure_policy = FailurePolicy.ContinueOnError;
    var state = BuildExecutionState.init(test_env.ctx.allocator, &test_env.ctx, request);
    defer state.deinit();
    state.stage_package_files_fn = &stagePackageFilesFailingPkgBWhenToggled;

    // First "build": pkg-b fails to stage (a stand-in for any transient,
    // content-independent staging failure ContinueOnError is meant to
    // tolerate). This must not abort, but it also must not cache the
    // resulting incomplete package set as if it were complete.
    split_partial_test_fail_pkg_b = true;
    try restoreOrStageSplitPackages(&state, &parsed, &workspace);
    try std.testing.expect(state.split_staging_errors_encountered);
    try std.testing.expectEqual(@as(usize, 1), state.staged_packages.items.len);

    // Second "build" with byte-for-byte identical inputs (same recipe, same
    // destdir contents), but this time pkg-b's staging succeeds too. If the
    // first, partial result had been cached, this would restore only 1
    // package from cache and wrongly report success instead of genuinely
    // re-staging both packages.
    split_partial_test_fail_pkg_b = false;
    try restoreOrStageSplitPackages(&state, &parsed, &workspace);
    try std.testing.expect(!state.split_staging_errors_encountered);
    try std.testing.expectEqual(@as(usize, 2), state.staged_packages.items.len);
}

test "executeBuild restores unpacked source tree from cache on unchanged rebuild" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const source_name = "dummy.txt";
    const source_path = try std.fs.path.join(test_env.ctx.allocator, &.{ test_env.path, source_name });
    defer test_env.ctx.allocator.free(source_path);
    {
        var file = try std.Io.Dir.createFileAbsolute(path_mod.currentIo(), source_path, .{});
        defer file.close(path_mod.currentIo());
        try file.writeStreamingAll(path_mod.currentIo(), "hello from source\n");
    }

    const kdl_text =
        \\source "dummy.txt"
        \\recipe {
        \\    name "source-cache-hit"
        \\    version "1.0"
        \\    release 1
        \\    archs "x86_64" "aarch64"
        \\}
        \\build {
        \\    script "test -f dummy.txt"
        \\}
        \\install {
        \\    script "mkdir -p $DESTDIR/share && cp dummy.txt $DESTDIR/share/"
        \\}
        \\package "source-cache-hit" {
        \\    files "share/dummy.txt"
        \\}
    ;

    var dummy = th.DummyClient.init(test_env.ctx.allocator);
    defer dummy.deinit();
    var vt: download.TransferClient.VTable = .{ .download_file = th.dummy_download_file };
    const client = download.TransferClient{ .ptr = @ptrCast(&dummy), .vtable = &vt };

    var warm_capture = CaptureEmitter.init(test_env.ctx.allocator);
    defer warm_capture.deinit();
    test_env.ctx.setEmitter(&warm_capture.emitter);
    {
        const request = try makeHermeticTestBuildRequest(test_env, kdl_text, client);
        defer test_env.ctx.allocator.free(request.cache_dir.?);
        var result = try executeBuildPlanWithTestRunner(&test_env.ctx, request);
        defer result.deinit();
        try std.testing.expectEqual(BuildStatus.success, result.status);
        try expectAllPathsWithinRoot(test_env.path, result.packages_created.items);
    }

    var hit_capture = CaptureEmitter.init(test_env.ctx.allocator);
    defer hit_capture.deinit();
    test_env.ctx.setEmitter(&hit_capture.emitter);
    {
        const request = try makeHermeticTestBuildRequest(test_env, kdl_text, client);
        defer test_env.ctx.allocator.free(request.cache_dir.?);
        var result = try executeBuildPlanWithTestRunner(&test_env.ctx, request);
        defer result.deinit();
        try std.testing.expectEqual(BuildStatus.success, result.status);
        try expectAllPathsWithinRoot(test_env.path, result.packages_created.items);
    }

    try std.testing.expect(hit_capture.contains("sources restored from cache"));
    try std.testing.expect(hit_capture.contains("source tree restored from cache"));
}

test "executeBuild applies global env to every phase and overlays per-phase env" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }
    var repo_setup = try th.setupBusyboxRepo(test_env);
    defer repo_setup.deinit();

    const kdl_text =
        \\recipe {
        \\    name "phase-env"
        \\    version "1.0"
        \\    release 1
        \\    depends "busybox"
        \\    archs "x86_64" "aarch64"
        \\    env GLOBAL_FLAG="global" SHARED_FLAG="base"
        \\}
        \\prepare {
        \\    env SHARED_FLAG="prepare-override"
        \\    script "test \"$GLOBAL_FLAG\" = \"global\" && test \"$SHARED_FLAG\" = \"prepare-override\" && mkdir -p dummy && printf built > dummy/hello.txt"
        \\}
        \\build {
        \\    env SHARED_FLAG="build-override"
        \\    script "test \"$GLOBAL_FLAG\" = \"global\" && test \"$SHARED_FLAG\" = \"build-override\" && test -f dummy/hello.txt"
        \\}
        \\check {
        \\    script "test \"$GLOBAL_FLAG\" = \"global\" && test \"$SHARED_FLAG\" = \"base\" && test -f dummy/hello.txt"
        \\}
        \\install {
        \\    env SHARED_FLAG="install-override"
        \\    script "test \"$GLOBAL_FLAG\" = \"global\" && test \"$SHARED_FLAG\" = \"install-override\" && mkdir -p $DESTDIR/dummy && cp dummy/hello.txt $DESTDIR/dummy/"
        \\}
        \\package "phase-env" {
        \\    files "dummy/hello.txt"
        \\}
    ;

    var dummy = th.DummyClient.init(test_env.ctx.allocator);
    defer dummy.deinit();
    var vt: download.TransferClient.VTable = .{ .download_file = th.dummy_download_file };
    const client = download.TransferClient{ .ptr = @ptrCast(&dummy), .vtable = &vt };

    const request = try makeHermeticTestBuildRequest(test_env, kdl_text, client);
    defer test_env.ctx.allocator.free(request.cache_dir.?);

    var result = try executeBuildPlanWithTestRunner(&test_env.ctx, request);
    defer result.deinit();

    try std.testing.expectEqual(BuildStatus.success, result.status);
    try std.testing.expectEqual(@as(usize, 1), result.packages_created.items.len);
}

test "executeBuild reruns changed check phase while restoring build" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }
    var repo_setup = try th.setupBusyboxRepo(test_env);
    defer repo_setup.deinit();

    const kdl_v1 =
        \\recipe {
        \\    name "cache-check"
        \\    version "1.0"
        \\    release 1
        \\    depends "busybox"
        \\    archs "x86_64" "aarch64"
        \\}
        \\build {
        \\    script "mkdir -p dummy && printf built > dummy/hello.txt"
        \\}
        \\check {
        \\    script "test -f dummy/hello.txt"
        \\}
        \\install {
        \\    script "mkdir -p $DESTDIR/dummy && cp dummy/hello.txt $DESTDIR/dummy/"
        \\}
        \\package "cache-check" {
        \\    files "dummy/hello.txt"
        \\}
    ;

    const kdl_v2 =
        \\recipe {
        \\    name "cache-check"
        \\    version "1.0"
        \\    release 1
        \\    depends "busybox"
        \\    archs "x86_64" "aarch64"
        \\}
        \\build {
        \\    script "mkdir -p dummy && printf built > dummy/hello.txt"
        \\}
        \\check {
        \\    script "test -f dummy/hello.txt && test -n \"second-check\""
        \\}
        \\install {
        \\    script "mkdir -p $DESTDIR/dummy && cp dummy/hello.txt $DESTDIR/dummy/"
        \\}
        \\package "cache-check" {
        \\    files "dummy/hello.txt"
        \\}
    ;

    var dummy = th.DummyClient.init(test_env.ctx.allocator);
    defer dummy.deinit();
    var vt: download.TransferClient.VTable = .{ .download_file = th.dummy_download_file };
    const client = download.TransferClient{ .ptr = @ptrCast(&dummy), .vtable = &vt };

    {
        var warm_capture = CaptureEmitter.init(test_env.ctx.allocator);
        defer warm_capture.deinit();
        test_env.ctx.setEmitter(&warm_capture.emitter);

        const request = try makeHermeticTestBuildRequest(test_env, kdl_v1, client);
        defer test_env.ctx.allocator.free(request.cache_dir.?);
        var result = try executeBuildPlanWithTestRunner(&test_env.ctx, request);
        defer result.deinit();
        try std.testing.expectEqual(BuildStatus.success, result.status);
        try expectAllPathsWithinRoot(test_env.path, result.packages_created.items);
    }

    var second_capture = CaptureEmitter.init(test_env.ctx.allocator);
    defer second_capture.deinit();
    test_env.ctx.setEmitter(&second_capture.emitter);
    {
        const request = try makeHermeticTestBuildRequest(test_env, kdl_v2, client);
        defer test_env.ctx.allocator.free(request.cache_dir.?);
        var result = try executeBuildPlanWithTestRunner(&test_env.ctx, request);
        defer result.deinit();
        try std.testing.expectEqual(BuildStatus.success, result.status);
        try expectAllPathsWithinRoot(test_env.path, result.packages_created.items);
    }

    try std.testing.expect(second_capture.contains("dependency profile restored from cache"));
    try std.testing.expect(second_capture.contains("phase restored from cache: build"));
    try std.testing.expect(!second_capture.contains("phase restored from cache: check"));
}

test "executeBuild reruns install when only a helper source read through MERE_SOURCES_DIR changes" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    // The first source is unpacked into the build directory. The helper is a
    // second source that no phase sees there; the install script reads it
    // through MERE_SOURCES_DIR, so the packaged payload depends on it.
    const main_path = try std.fs.path.join(test_env.ctx.allocator, &.{ test_env.path, "main.txt" });
    defer test_env.ctx.allocator.free(main_path);
    {
        var file = try std.Io.Dir.createFileAbsolute(path_mod.currentIo(), main_path, .{});
        defer file.close(path_mod.currentIo());
        try file.writeStreamingAll(path_mod.currentIo(), "main source\n");
    }
    const helper_path = try std.fs.path.join(test_env.ctx.allocator, &.{ test_env.path, "helper.txt" });
    defer test_env.ctx.allocator.free(helper_path);

    const kdl_text =
        \\source "main.txt"
        \\source "helper.txt"
        \\recipe {
        \\    name "helper-source"
        \\    version "1.0"
        \\    release 1
        \\    archs "x86_64" "aarch64"
        \\}
        \\install {
        \\    script "mkdir -p $DESTDIR/share && cp $MERE_SOURCES_DIR/helper.txt $DESTDIR/share/helper.txt"
        \\}
        \\package "helper-source" {
        \\    files "share/helper.txt"
        \\}
    ;

    var dummy = th.DummyClient.init(test_env.ctx.allocator);
    defer dummy.deinit();
    var vt: download.TransferClient.VTable = .{ .download_file = th.dummy_download_file };
    const client = download.TransferClient{ .ptr = @ptrCast(&dummy), .vtable = &vt };

    var first_archive: []u8 = &.{};
    defer test_env.ctx.allocator.free(first_archive);
    {
        var file = try std.Io.Dir.createFileAbsolute(path_mod.currentIo(), helper_path, .{});
        defer file.close(path_mod.currentIo());
        try file.writeStreamingAll(path_mod.currentIo(), "helper version one\n");
    }
    {
        const request = try makeHermeticTestBuildRequest(test_env, kdl_text, client);
        defer test_env.ctx.allocator.free(request.cache_dir.?);
        var result = try executeBuildPlanWithTestRunner(&test_env.ctx, request);
        defer result.deinit();
        try std.testing.expectEqual(BuildStatus.success, result.status);
        try std.testing.expectEqual(@as(usize, 1), result.packages_created.items.len);
        first_archive = try test_env.ctx.allocator.dupe(u8, std.fs.path.basename(result.packages_created.items[0]));
    }

    // Change only the helper. The build cache is kept, as in the reported
    // case; the source cache and workspaces are cleared, as `mere dev clean
    // --sources --workspaces` does.
    {
        const source_cache = try std.fs.path.join(test_env.ctx.allocator, &.{ test_env.path, "source-cache" });
        defer test_env.ctx.allocator.free(source_cache);
        path_mod.deleteTreeAbsolute(source_cache) catch {};
        var file = try std.Io.Dir.createFileAbsolute(path_mod.currentIo(), helper_path, .{});
        defer file.close(path_mod.currentIo());
        try file.writeStreamingAll(path_mod.currentIo(), "helper version two, changed\n");
    }
    var second_capture = CaptureEmitter.init(test_env.ctx.allocator);
    defer second_capture.deinit();
    test_env.ctx.setEmitter(&second_capture.emitter);
    {
        const request = try makeHermeticTestBuildRequest(test_env, kdl_text, client);
        defer test_env.ctx.allocator.free(request.cache_dir.?);
        var result = try executeBuildPlanWithTestRunner(&test_env.ctx, request);
        defer result.deinit();
        try std.testing.expectEqual(BuildStatus.success, result.status);
        try std.testing.expectEqual(@as(usize, 1), result.packages_created.items.len);
        // The archive name carries the payload hash, so equal names mean the
        // stale helper was packaged.
        const second_archive = std.fs.path.basename(result.packages_created.items[0]);
        try std.testing.expect(!std.mem.eql(u8, first_archive, second_archive));
    }
    try std.testing.expect(!second_capture.contains("phase restored from cache: install"));
}

fn sweepSplitReport(allocator: std.mem.Allocator, destdir: []const u8, root: []const u8) error{OutOfMemory}!void {
    // The context is built on a reliable allocator; only the allocator the
    // report uses is made to fail.
    var base = mere.Context.init(std.testing.allocator, root);
    defer base.deinit();
    var ctx = base;
    ctx.allocator = allocator;

    // The report only reads these; the staging directory names are never used.
    var dir_a = [_]u8{'a'};
    var dir_b = [_]u8{'b'};
    var copied_a = [_][]const u8{ "usr/bin/shared", "usr/bin/only-a" };
    var copied_b = [_][]const u8{"usr/bin/shared"};
    const staged = [_]StagedPackage{
        .{ .pkg_index = 0, .staging_dir = dir_a[0..], .copied_files = copied_a[0..] },
        .{ .pkg_index = 1, .staging_dir = dir_b[0..], .copied_files = copied_b[0..] },
    };
    var report = collectSplitStagingReport(&ctx, &staged, destdir) catch return error.OutOfMemory;
    report.deinit(allocator);
}

test "collectSplitStagingReport releases its allocations on every failure point" {
    const th = @import("test_helpers.zig");
    var env = try th.createTestEnv();
    defer {
        env.cleanup();
        std.testing.allocator.destroy(env);
    }
    const a = env.ctx.allocator;
    const destdir = try std.fs.path.join(a, &.{ env.path, "sweep-dest" });
    defer a.free(destdir);
    for ([_][]const u8{ "shared", "only-a", "orphan-one", "orphan-two" }) |name| {
        const file = try std.fs.path.join(a, &.{ destdir, "usr", "bin", name });
        defer a.free(file);
        var parent = try path_mod.makePathAndOpenDir(std.fs.path.dirname(file).?);
        parent.close(path_mod.currentIo());
        var handle = try std.Io.Dir.createFileAbsolute(path_mod.currentIo(), file, .{});
        handle.close(path_mod.currentIo());
    }
    try std.testing.checkAllAllocationFailures(std.testing.allocator, sweepSplitReport, .{ destdir, env.path });
}
