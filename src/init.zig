const std = @import("std");
const linux = std.os.linux;
const Context = @import("mere.zig").Context;
const errors = @import("errors.zig");
const path_mod = @import("path.zig");
const config_mod = @import("config.zig");
const download_mod = @import("download.zig");
const publish = @import("publish.zig");
const sign_mod = @import("sign.zig");
const sign_io = @import("sign_io.zig");

const official_key_fingerprint = "eb3877e48560eaa832db2901e6b6ed36798d49831c76ffb66a2eb20010611265";
const official_fingerprints = [_][]const u8{official_key_fingerprint};

// The accepted bootstrap config is one repository stanza with a fixed name
// and URL, bounded scalar options, and at most eight 64-character key pins.
// That structural payload is under 1 KiB; 16 KiB leaves ample room for
// comments/formatting while bounding the transfer independently of the generic
// config parser's separate file limit.
const max_official_fingerprints: usize = 8;
const official_config_max_bytes: u64 = 16 * 1024;
const official_key_max_bytes: u64 = sign_io.public_key_file_size;

const BootstrapPolicy = struct {
    config_url: [:0]const u8,
    key_url: [:0]const u8,
    repo_url: []const u8,
    current_key_fingerprint: []const u8,
    approved_fingerprints: []const []const u8,
    config_max_bytes: u64,
    key_max_bytes: u64,
};

const official_bootstrap_policy = BootstrapPolicy{
    .config_url = "https://pkgs.merelinux.org/config.kdl",
    .key_url = "https://pkgs.merelinux.org/mere.pub",
    .repo_url = "https://pkgs.merelinux.org/mere",
    .current_key_fingerprint = official_key_fingerprint,
    .approved_fingerprints = &official_fingerprints,
    .config_max_bytes = official_config_max_bytes,
    .key_max_bytes = official_key_max_bytes,
};

const Std = errors.StandardErrors;
pub const InitError = Std.OutOfMemory || Std.FileSystem || Std.PermissionDenied || Std.InvalidInput ||
    download_mod.DownloadError || publish.Error || sign_mod.SignError || error{
    ParseError,
    ReadError,
    InvalidConfig,
    InvalidOfficialConfig,
    InvalidOfficialKey,
    StagingUnavailable,
    UntrustedOfficialKey,
    KeyConflict,
    InvalidBootstrapDestination,
    BootstrapStateChanged,
};

fn mapInitFsError(err: anyerror) InitError {
    return switch (err) {
        error.OutOfMemory => InitError.OutOfMemory,
        error.AccessDenied, error.PermissionDenied => InitError.PermissionDenied,
        error.NameTooLong, error.BadPathName, error.InvalidUtf8 => InitError.InvalidInput,
        else => InitError.FileSystem,
    };
}

/// Directory specification for initialization
pub const DirSpec = struct {
    path: []const u8,
    mode: u32,
    description: []const u8,
};

/// Options for initialization
pub const InitOptions = struct {
    /// If true, show what would be done without doing it
    dry_run: bool = false,
    /// If true, show detailed information.
    verbose: bool = false,
    /// If true, initialize directories only and do not download official defaults.
    no_defaults: bool = false,
};

/// Result of initialization check
pub const CheckResult = struct {
    path: []const u8,
    status: Status,
    expected_mode: u32,
    actual_mode: ?u32,
    expected_owner: []const u8,
    actual_owner: ?[]const u8,

    pub const Status = enum {
        ok,
        missing,
        wrong_permissions,
        wrong_ownership,
        not_directory,
    };
};

pub const SetupAction = enum {
    skipped,
    preserved,
    already_present,
    would_install,
    installed,
};

/// Result of initialization operation
pub const InitResult = struct {
    allocator: std.mem.Allocator,
    checks: std.ArrayList(CheckResult),
    changes_applied: usize,
    issues_found: usize,
    config_action: SetupAction = .skipped,
    key_action: SetupAction = .skipped,
    key_path: ?[]const u8 = null,

    pub fn init(allocator: std.mem.Allocator) InitResult {
        return InitResult{
            .allocator = allocator,
            .checks = .empty,
            .changes_applied = 0,
            .issues_found = 0,
        };
    }

    pub fn deinit(self: *InitResult) void {
        for (self.checks.items) |check| {
            self.allocator.free(check.path);
            self.allocator.free(check.expected_owner);
            if (check.actual_owner) |owner| {
                self.allocator.free(owner);
            }
        }
        if (self.key_path) |key_path| self.allocator.free(key_path);
        self.checks.deinit(self.allocator);
    }
};

/// Required directory layout with specifications
fn getRequiredDirectories(allocator: std.mem.Allocator, root: []const u8) ![]DirSpec {
    var list: std.ArrayList(DirSpec) = .empty;
    errdefer list.deinit(allocator);

    const dirs = [_]struct { rel: []const u8, mode: u32, desc: []const u8 }{
        .{ .rel = "mere", .mode = 0o755, .desc = "Mere root directory" },
        .{ .rel = "mere/keys", .mode = 0o755, .desc = "System public keys directory" },
        .{ .rel = "mere/store", .mode = 0o1777, .desc = "Package store (world-writable with sticky bit)" },
        .{ .rel = "mere/store/.incoming", .mode = 0o1777, .desc = "Store incoming staging (world-writable with sticky bit)" },
        .{ .rel = "mere/dev", .mode = 0o755, .desc = "Development root directory" },
        .{ .rel = "mere/dev/build", .mode = 0o1777, .desc = "Build workspaces (world-writable with sticky bit)" },
        .{ .rel = "mere/dev/outputs", .mode = 0o1777, .desc = "Build outputs (world-writable with sticky bit)" },
        .{ .rel = "mere/dev/repo", .mode = 0o1777, .desc = "Repository sources (world-writable with sticky bit)" },
        .{ .rel = "mere/dev/cache", .mode = 0o1777, .desc = "Development cache root (world-writable with sticky bit)" },
        .{ .rel = "mere/dev/cache/sources", .mode = 0o1777, .desc = "Source cache for local builds (world-writable with sticky bit)" },
        .{ .rel = "mere/dev/cache/build", .mode = 0o1777, .desc = "Build cache for local builds (world-writable with sticky bit)" },
        .{ .rel = "mere/cache", .mode = 0o1777, .desc = "Download cache (world-writable with sticky bit)" },
        .{ .rel = "mere/cache/repos", .mode = 0o1777, .desc = "Repository cache (world-writable with sticky bit)" },
        .{ .rel = "mere/cache/packages", .mode = 0o1777, .desc = "Shared package archive cache (world-writable with sticky bit)" },
        .{ .rel = "mere/profiles", .mode = 0o1777, .desc = "Profile root directory (world-writable with sticky bit for user profiles)" },
        .{ .rel = "mere/profiles/system", .mode = 0o755, .desc = "System profile (privileged-only)" },
        .{ .rel = "mere/gc-roots", .mode = 0o755, .desc = "GC roots directory" },
        .{ .rel = "mere/gc-roots/profiles", .mode = 0o755, .desc = "Profile GC roots (system and named profiles)" },
    };

    for (dirs) |dir| {
        const full_path = try std.fs.path.join(allocator, &.{ root, dir.rel });
        try list.append(allocator, DirSpec{
            .path = full_path,
            .mode = dir.mode,
            .description = dir.desc,
        });
    }

    return list.toOwnedSlice(allocator);
}

/// Check if running as root. Retained for callers that legitimately
/// need to differentiate (e.g. ownership reporting). `mere store init`
/// itself does not gate on this — it defers to filesystem permissions.
fn isRoot() bool {
    return std.os.linux.geteuid() == 0;
}

/// Get ownership information for a path
fn getOwnership(allocator: std.mem.Allocator, path: []const u8) ![]const u8 {
    const path_z = try allocator.dupeSentinel(u8, path, 0);
    defer allocator.free(path_z);

    var statx = std.mem.zeroes(std.os.linux.Statx);
    switch (std.os.linux.errno(std.os.linux.statx(std.posix.AT.FDCWD, path_z, 0, .{
        .UID = true,
        .GID = true,
    }, &statx))) {
        .SUCCESS => {},
        .NOENT => return try allocator.dupe(u8, "not found"),
        .ACCES, .PERM => return InitError.PermissionDenied,
        .NAMETOOLONG => return InitError.InvalidInput,
        else => return InitError.FileSystem,
    }

    return allocator.print("uid:{d} gid:{d}", .{ statx.uid, statx.gid });
}

/// Check a single directory
fn checkDirectory(
    allocator: std.mem.Allocator,
    spec: DirSpec,
) !CheckResult {
    var result = CheckResult{
        .path = try allocator.dupe(u8, spec.path),
        .status = .ok,
        .expected_mode = spec.mode,
        .actual_mode = null,
        .expected_owner = try allocator.dupe(u8, "uid:0 gid:0"),
        .actual_owner = null,
    };

    const stat = std.Io.Dir.cwd().statFile(path_mod.currentIo(), spec.path, .{}) catch |err| {
        return switch (err) {
            error.FileNotFound => {
                result.status = .missing;
                return result;
            },
            else => mapInitFsError(err),
        };
    };

    // Check if it's a directory
    if (stat.kind != .directory) {
        result.status = .not_directory;
        return result;
    }

    // Get actual mode (only permission bits)
    result.actual_mode = @as(u32, @intCast(stat.permissions.toMode() & 0o7777));

    // Check permissions
    if (result.actual_mode.? != spec.mode) {
        result.status = .wrong_permissions;
    }

    // Record actual ownership for reporting. Ownership is informational
    // only — `mere store init` does not manage ownership; the filesystem
    // assigns it based on who creates the directory.
    result.actual_owner = try getOwnership(allocator, spec.path);

    return result;
}

/// Create a directory with specified permissions
fn createDirectory(path: []const u8, mode: u32) !void {
    std.Io.Dir.cwd().createDirPath(path_mod.currentIo(), path) catch |err| {
        return switch (err) {
            error.PathAlreadyExists => {}, // Already exists is ok
            else => mapInitFsError(err),
        };
    };

    var dir = std.Io.Dir.cwd().openDir(path_mod.currentIo(), path, .{ .iterate = true }) catch |err| {
        return mapInitFsError(err);
    };
    defer dir.close(path_mod.currentIo());

    dir.setPermissions(path_mod.currentIo(), .fromMode(mode)) catch |err| {
        return mapInitFsError(err);
    };
}

/// Set ownership of a directory to root:root
fn setOwnership(path: []const u8) !void {
    var dir = std.Io.Dir.cwd().openDir(path_mod.currentIo(), path, .{ .iterate = true }) catch |err| {
        return mapInitFsError(err);
    };
    defer dir.close(path_mod.currentIo());

    dir.setOwner(path_mod.currentIo(), 0, 0) catch |err| {
        return mapInitFsError(err);
    };
}

fn setDirectoryPermissions(path: []const u8, mode: u32) !void {
    var dir = std.Io.Dir.cwd().openDir(path_mod.currentIo(), path, .{ .iterate = true }) catch |err| {
        return mapInitFsError(err);
    };
    defer dir.close(path_mod.currentIo());

    dir.setPermissions(path_mod.currentIo(), .fromMode(mode)) catch |err| {
        return mapInitFsError(err);
    };
}

/// Fix a single directory.
///
/// Only filesystem state we manage is existence and mode bits.
/// Ownership inherits from whoever invoked `mere store init` — if
/// that's root, dirs end up root-owned; if a user, user-owned.
fn fixDirectory(spec: DirSpec, check: CheckResult) !void {
    switch (check.status) {
        .ok => {}, // Nothing to fix
        .missing => {
            try createDirectory(spec.path, spec.mode);
        },
        .wrong_permissions => {
            try setDirectoryPermissions(spec.path, spec.mode);
        },
        .wrong_ownership => {
            // Unreachable in normal flow — checkDirectory no longer
            // flags this status. Retained for safety if a caller
            // constructs a CheckResult manually with this status.
            try setDirectoryPermissions(spec.path, spec.mode);
        },
        .not_directory => {
            return InitError.InvalidInput; // Cannot fix - path exists but is not a directory
        },
    }
}

/// Initialize and validate Mere filesystem layout.
///
/// Access is gated by filesystem permissions, not by uid. If the
/// invoking user can write to the prefix, init succeeds; if not,
/// the filesystem returns EACCES at the failing operation.
const BootstrapPlan = struct {
    allocator: std.mem.Allocator,
    config_path: []const u8,
    key_dir_path: []const u8,
    key_path: []const u8,
    config_action: SetupAction,
    key_action: SetupAction,

    fn deinit(self: *BootstrapPlan) void {
        self.allocator.free(self.config_path);
        self.allocator.free(self.key_dir_path);
        self.allocator.free(self.key_path);
    }

    fn needsConfig(self: *const BootstrapPlan) bool {
        return self.config_action == .would_install;
    }

    fn needsKey(self: *const BootstrapPlan) bool {
        return self.key_action == .would_install;
    }
};

const PreparedBootstrap = struct {
    allocator: std.mem.Allocator,
    staging: ?path_mod.TempDir = null,
    config_path: ?[]const u8 = null,
    key_path: ?[]const u8 = null,

    fn deinit(self: *PreparedBootstrap) void {
        if (self.staging) |*staging| staging.cleanup();
        if (self.config_path) |path| self.allocator.free(path);
        if (self.key_path) |path| self.allocator.free(path);
    }
};

fn entryExists(absolute_path: []const u8) !bool {
    _ = std.Io.Dir.cwd().statFile(path_mod.currentIo(), absolute_path, .{ .follow_symlinks = false }) catch |err| return switch (err) {
        error.FileNotFound => false,
        else => mapInitFsError(err),
    };
    return true;
}

fn requireRegularConfigFile(ctx: *Context, file_path: []const u8) !void {
    const stat = std.Io.Dir.cwd().statFile(path_mod.currentIo(), file_path, .{ .follow_symlinks = false }) catch |err| return mapInitFsError(err);
    if (stat.kind != .file) {
        ctx.setDiagnosticContext(file_path, "configuration destination is not a regular file; it was preserved");
        return InitError.InvalidBootstrapDestination;
    }
}

fn requireRealDirectoryIfPresent(ctx: *Context, absolute_path: []const u8) !void {
    const stat = std.Io.Dir.cwd().statFile(path_mod.currentIo(), absolute_path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return mapInitFsError(err),
    };
    if (stat.kind != .directory) {
        ctx.setDiagnosticContext(absolute_path, "bootstrap directory path must be a real directory; symlinks and other file types are refused");
        return InitError.InvalidBootstrapDestination;
    }
}

fn isApprovedFingerprint(fingerprint: []const u8, policy: BootstrapPolicy) bool {
    for (policy.approved_fingerprints) |approved| {
        if (std.mem.eql(u8, fingerprint, approved)) return true;
    }
    return false;
}

fn configUsesOfficialKey(config: *const config_mod.Config, policy: BootstrapPolicy) bool {
    for (config.repos.items) |repo| {
        for (repo.trusted_fingerprints.items) |fingerprint| {
            if (isApprovedFingerprint(fingerprint, policy)) return true;
        }
    }
    return false;
}

/// Inspect only keys rooted in the selected store. A matching key in HOME
/// must not make first-use setup appear complete for an alternate root.
fn rootHasFingerprint(allocator: std.mem.Allocator, key_dir_path: []const u8, fingerprint: []const u8) !bool {
    var keys = try sign_mod.scanKeyDirectory(allocator, key_dir_path);
    defer {
        for (keys.items) |*key| key.deinit(allocator);
        keys.deinit(allocator);
    }
    for (keys.items) |key| {
        if (std.mem.eql(u8, key.fingerprint, fingerprint)) return true;
    }
    return false;
}

/// Keep any existing `mere.pub` intact during custom setup or rotation. The
/// key loader scans every `.pub` file, so the current release key can be added
/// alongside it without changing the existing key's identity.
fn chooseCurrentKeyAlternatePath(
    ctx: *Context,
    key_dir_path: []const u8,
    default_key_path: []const u8,
    policy: BootstrapPolicy,
) !?[]const u8 {
    if (!try entryExists(default_key_path)) return null;

    const prefix_len = @min(@as(usize, 16), policy.current_key_fingerprint.len);
    const alternate_name = try ctx.allocator.print("mere-{s}.pub", .{policy.current_key_fingerprint[0..prefix_len]});
    defer ctx.allocator.free(alternate_name);
    const alternate_path = try std.fs.path.join(ctx.allocator, &.{ key_dir_path, alternate_name });
    errdefer ctx.allocator.free(alternate_path);
    if (try entryExists(alternate_path)) {
        ctx.setDiagnosticContext(alternate_path, "the release-key destination already exists and was preserved");
        return InitError.KeyConflict;
    }
    return alternate_path;
}

fn configTrustsFingerprint(config: *const config_mod.Config, fingerprint: []const u8) bool {
    for (config.repos.items) |repo| {
        for (repo.trusted_fingerprints.items) |trusted| {
            if (std.mem.eql(u8, trusted, fingerprint)) return true;
        }
    }
    return false;
}

fn rootHasKeyForConfig(
    allocator: std.mem.Allocator,
    key_dir_path: []const u8,
    config: *const config_mod.Config,
    policy: BootstrapPolicy,
) !bool {
    var keys = try sign_mod.scanKeyDirectory(allocator, key_dir_path);
    defer {
        for (keys.items) |*key| key.deinit(allocator);
        keys.deinit(allocator);
    }
    for (keys.items) |key| {
        for (config.repos.items) |repo| {
            for (repo.trusted_fingerprints.items) |trusted| {
                if (isApprovedFingerprint(trusted, policy) and std.mem.eql(u8, trusted, key.fingerprint)) return true;
            }
        }
    }
    return false;
}

fn validateOfficialConfig(ctx: *Context, file_path: []const u8, policy: BootstrapPolicy) !void {
    var config = config_mod.readConfigFile(ctx, file_path) catch |err| switch (err) {
        error.OutOfMemory => return err,
        error.InvalidConfig, error.ParseError, error.ReadError => {
            ctx.setDiagnosticContext(file_path, "downloaded official repository config is malformed or invalid");
            return InitError.InvalidOfficialConfig;
        },
        else => return err,
    };
    defer config.deinit();
    config.validate() catch |err| switch (err) {
        error.OutOfMemory => return err,
        error.InvalidConfig => {
            ctx.setDiagnosticContext(file_path, "downloaded official repository config failed validation");
            return InitError.InvalidOfficialConfig;
        },
    };
    if (config.color != null or config.init_provider != null or
        config.sync_interval_seconds != config_mod.default_sync_interval_seconds or
        config.sync_timeout_seconds != config_mod.default_sync_timeout_seconds)
    {
        return ctx.fail(InitError.InvalidOfficialConfig, file_path, "official bootstrap config may not change global settings");
    }

    // This bootstrap accepts one repository stanza at the official URL,
    // unchanged global/repository settings, and only release-approved pins.
    if (config.repos.items.len != 1) {
        return ctx.fail(InitError.InvalidOfficialConfig, file_path, "official bootstrap config must contain exactly one repository");
    }
    const repo = &config.repos.items[0];
    if (!std.mem.eql(u8, repo.name, "mere") or !std.mem.eql(u8, repo.url, policy.repo_url) or
        repo.priority != 100 or !repo.enabled or
        repo.sync_interval_seconds != config_mod.default_sync_interval_seconds or
        repo.sync_timeout_seconds != config_mod.default_sync_timeout_seconds)
    {
        return ctx.fail(InitError.InvalidOfficialConfig, file_path, "official bootstrap config has unexpected repository identity or options");
    }
    if (repo.trusted_fingerprints.items.len == 0 or repo.trusted_fingerprints.items.len > max_official_fingerprints) {
        return ctx.fail(InitError.InvalidOfficialConfig, file_path, "official bootstrap config must contain between one and eight trusted fingerprints");
    }
    var trusts_current_key = false;
    for (repo.trusted_fingerprints.items) |fingerprint| {
        if (!isApprovedFingerprint(fingerprint, policy)) {
            return ctx.fail(InitError.InvalidOfficialConfig, file_path, "official bootstrap config contains a fingerprint not approved by this release");
        }
        if (std.mem.eql(u8, fingerprint, policy.current_key_fingerprint)) trusts_current_key = true;
    }
    if (!trusts_current_key) {
        return ctx.fail(InitError.InvalidOfficialConfig, file_path, "official bootstrap config does not trust this release's current repository key");
    }
}

fn validateOfficialKey(ctx: *Context, file_path: []const u8, policy: BootstrapPolicy) !void {
    const public_key = sign_mod.PublicKey.loadFromFile(file_path) catch |err| switch (err) {
        error.InvalidKey => {
            ctx.setDiagnosticContext(file_path, "downloaded official public key has an invalid Mere key-file format");
            return InitError.InvalidOfficialKey;
        },
        else => return err,
    };
    const fingerprint = try public_key.fingerprint(ctx.allocator);
    defer ctx.allocator.free(fingerprint);
    if (!std.mem.eql(u8, fingerprint, policy.current_key_fingerprint)) {
        ctx.setDiagnosticContextFmt(file_path, "expected current key fingerprint {s}, observed {s}", .{ policy.current_key_fingerprint, fingerprint });
        return InitError.UntrustedOfficialKey;
    }
}

fn planBootstrap(ctx: *Context, no_defaults: bool, policy: BootstrapPolicy) !BootstrapPlan {
    const config_path = try config_mod.getSystemConfigPath(ctx);
    errdefer ctx.allocator.free(config_path);
    const key_dir_path = try std.fs.path.join(ctx.allocator, &.{ ctx.root_path, "mere", "keys" });
    errdefer ctx.allocator.free(key_dir_path);
    const mere_dir_path = try std.fs.path.join(ctx.allocator, &.{ ctx.root_path, "mere" });
    defer ctx.allocator.free(mere_dir_path);
    try requireRealDirectoryIfPresent(ctx, mere_dir_path);
    try requireRealDirectoryIfPresent(ctx, key_dir_path);
    const key_path = try std.fs.path.join(ctx.allocator, &.{ key_dir_path, "mere.pub" });
    errdefer ctx.allocator.free(key_path);

    var plan = BootstrapPlan{
        .allocator = ctx.allocator,
        .config_path = config_path,
        .key_dir_path = key_dir_path,
        .key_path = key_path,
        .config_action = .skipped,
        .key_action = .skipped,
    };
    if (no_defaults) return plan;

    const config_exists = try entryExists(config_path);
    if (config_exists) {
        try requireRegularConfigFile(ctx, config_path);
        var config = try config_mod.readConfigFileNonblocking(ctx, config_path, ctx.allocator);
        defer config.deinit();
        if (!configUsesOfficialKey(&config, policy)) {
            plan.config_action = .preserved;
            return plan;
        }
        plan.config_action = .already_present;

        if (configTrustsFingerprint(&config, policy.current_key_fingerprint)) {
            if (try rootHasFingerprint(ctx.allocator, key_dir_path, policy.current_key_fingerprint)) {
                plan.key_action = .already_present;
                return plan;
            }
        } else if (try rootHasKeyForConfig(ctx.allocator, key_dir_path, &config, policy)) {
            // An older installed key remains usable when a preserved config
            // explicitly trusts that approved identity, even after rotation.
            plan.key_action = .already_present;
            return plan;
        } else {
            ctx.setDiagnosticContext(config_path, "this existing config trusts an approved older key that is not present in the selected root; restore that key or update the config explicitly");
            return InitError.KeyConflict;
        }
    } else {
        plan.config_action = .would_install;
        if (try rootHasFingerprint(ctx.allocator, key_dir_path, policy.current_key_fingerprint)) {
            plan.key_action = .already_present;
            return plan;
        }
    }

    if (try entryExists(key_path)) {
        const alternate_path = try chooseCurrentKeyAlternatePath(ctx, key_dir_path, key_path, policy);
        if (alternate_path) |alternate| {
            ctx.allocator.free(plan.key_path);
            plan.key_path = alternate;
        }
    }
    plan.key_action = .would_install;
    return plan;
}

fn stageBootstrap(
    ctx: *Context,
    plan: *const BootstrapPlan,
    supplied_client: ?download_mod.TransferClient,
    policy: BootstrapPolicy,
) !PreparedBootstrap {
    var prepared = PreparedBootstrap{ .allocator = ctx.allocator };
    errdefer prepared.deinit();
    if (!plan.needsConfig() and !plan.needsKey()) return prepared;

    prepared.staging = path_mod.createPrivateTempDir(ctx, "mere-init") catch |err| {
        ctx.setDiagnosticContext("/tmp", "official setup needs writable private temporary storage; use --no-defaults for an offline or custom root");
        return if (err == error.OutOfMemory) InitError.OutOfMemory else InitError.StagingUnavailable;
    };
    const staging_root = try std.fs.path.join(ctx.allocator, &.{ "/tmp", prepared.staging.?.sub_path });
    defer ctx.allocator.free(staging_root);
    if (plan.needsConfig()) prepared.config_path = try std.fs.path.join(ctx.allocator, &.{ staging_root, "config.kdl" });
    if (plan.needsKey()) prepared.key_path = try std.fs.path.join(ctx.allocator, &.{ staging_root, "mere.pub" });

    var owned_client: ?*download_mod.HttpTransferClient = null;
    defer if (owned_client) |client| download_mod.HttpTransferClient.cleanupFn(ctx, client);
    const client = supplied_client orelse blk: {
        const http_client = download_mod.HttpTransferClient.init(ctx, "mere") catch |err| return err;
        owned_client = http_client;
        break :blk http_client.client();
    };

    if (prepared.config_path) |file_path| {
        try download_mod.downloadFile(client, ctx, policy.config_url, file_path, .{
            .timeout = 15,
            .total_timeout_seconds = 60,
            .max_bytes = policy.config_max_bytes,
            .https_only = true,
            .allow_resume = false,
        });
        try validateOfficialConfig(ctx, file_path, policy);
    }
    if (prepared.key_path) |file_path| {
        try download_mod.downloadFile(client, ctx, policy.key_url, file_path, .{
            .timeout = 15,
            .total_timeout_seconds = 60,
            .max_bytes = policy.key_max_bytes,
            .https_only = true,
            .allow_resume = false,
        });
        try validateOfficialKey(ctx, file_path, policy);
    }
    return prepared;
}

fn publishBootstrapFile(ctx: *Context, dir: std.Io.Dir, name: []const u8, source_path: []const u8, target_path: []const u8, max_bytes: u64) !publish.Outcome {
    var staged = try publish.beginFile(ctx, dir, name, .{
        .guarantee = .durable,
        .replace = false,
        .permissions = .fromMode(0o600),
    });
    defer staged.abort();

    const source = std.Io.Dir.openFileAbsolute(path_mod.currentIo(), source_path, .{}) catch |err| {
        return mapInitFsError(err);
    };
    defer source.close(path_mod.currentIo());
    const stat = try source.stat(path_mod.currentIo());
    if (stat.size > max_bytes) {
        return ctx.failFmt(error.DownloadTooLarge, source_path, "staged bootstrap file exceeds the {d}-byte limit", .{max_bytes});
    }
    const bytes = try ctx.allocator.alloc(u8, stat.size);
    defer ctx.allocator.free(bytes);
    const bytes_read = try source.readPositionalAll(path_mod.currentIo(), bytes, 0);
    if (@as(u64, @intCast(bytes_read)) != stat.size) {
        return ctx.fail(error.ReadError, source_path, "staged bootstrap file changed or was truncated before publication");
    }
    staged.file.writeStreamingAll(path_mod.currentIo(), bytes) catch |err| return mapInitFsError(err);
    // Public setup files need to remain readable even under a restrictive
    // process umask; the staged inode is not visible at its destination yet.
    staged.file.setPermissions(path_mod.currentIo(), .fromMode(0o644)) catch |err| return mapInitFsError(err);

    return staged.publish() catch |err| {
        if (err == error.PublishedNotDurable) {
            return ctx.fail(err, target_path, "file is visible but its directory entry may not survive power loss; rerun store init to repair durability");
        }
        return err;
    };
}

/// Directories opened without following symlinks, relative to the selected
/// root, and held for the whole locked publication. Linux-only `/proc/self/fd`
/// paths let path-based helpers (key scanning, config reads) act on exactly
/// these directories.
const PinnedDirs = struct {
    mere: std.Io.Dir,
    keys: std.Io.Dir,
    mere_proc: [48]u8 = undefined,
    mere_proc_len: usize = 0,
    keys_proc: [48]u8 = undefined,
    keys_proc_len: usize = 0,

    fn merePath(self: *const PinnedDirs) []const u8 {
        return self.mere_proc[0..self.mere_proc_len];
    }

    fn keysPath(self: *const PinnedDirs) []const u8 {
        return self.keys_proc[0..self.keys_proc_len];
    }

    fn close(self: *PinnedDirs) void {
        self.keys.close(path_mod.currentIo());
        self.mere.close(path_mod.currentIo());
    }
};

fn openPinnedChild(ctx: *Context, parent: std.Io.Dir, name: [:0]const u8, display: []const u8) !std.Io.Dir {
    const rc = linux.openat(parent.handle, name.ptr, .{
        .ACCMODE = .RDONLY,
        .DIRECTORY = true,
        .NOFOLLOW = true,
        .CLOEXEC = true,
    }, 0);
    switch (linux.errno(rc)) {
        .SUCCESS => return .{ .handle = @intCast(rc) },
        .LOOP, .NOTDIR => {
            ctx.setDiagnosticContext(display, "bootstrap directory path must be a real directory; symlinks and other file types are refused");
            return InitError.InvalidBootstrapDestination;
        },
        .NOENT => {
            ctx.setDiagnosticContext(display, "bootstrap directory disappeared during setup");
            return InitError.BootstrapStateChanged;
        },
        else => return InitError.FileSystem,
    }
}

fn openPinnedDirs(ctx: *Context, plan: *const BootstrapPlan) !PinnedDirs {
    var root = path_mod.openExistingDir(ctx.root_path) catch |err| return mapInitFsError(err);
    defer root.close(path_mod.currentIo());
    const mere = try openPinnedChild(ctx, root, "mere", plan.key_dir_path);
    errdefer mere.close(path_mod.currentIo());
    const keys = try openPinnedChild(ctx, mere, "keys", plan.key_dir_path);
    errdefer keys.close(path_mod.currentIo());
    var pinned = PinnedDirs{ .mere = mere, .keys = keys };
    pinned.mere_proc_len = (try std.mem.print(&pinned.mere_proc, "/proc/self/fd/{d}", .{mere.handle})).len;
    pinned.keys_proc_len = (try std.mem.print(&pinned.keys_proc, "/proc/self/fd/{d}", .{keys.handle})).len;
    return pinned;
}

/// Persist the root's ancestor entries. A directory the caller cannot open
/// (searchable but unreadable) ends the walk instead of failing setup.
fn syncRootParentChain(ctx: *Context) !void {
    var parent_path = std.fs.path.dirname(ctx.root_path) orelse return;
    while (true) {
        var parent = path_mod.openExistingDir(parent_path) catch |err| switch (err) {
            error.AccessDenied, error.PermissionDenied => return,
            else => return err,
        };
        defer parent.close(path_mod.currentIo());
        try publish.syncDir(parent);
        if (std.mem.eql(u8, parent_path, "/")) return;
        parent_path = std.fs.path.dirname(parent_path) orelse "/";
    }
}

/// fsync the regular file that satisfied the pin, so a key written by another
/// setup process is durable before a config that depends on it.
fn syncExistingKeyFile(ctx: *Context, pinned: *const PinnedDirs, plan: *const BootstrapPlan, policy: BootstrapPolicy) !void {
    var keys = try sign_mod.scanKeyDirectory(ctx.allocator, pinned.keysPath());
    defer {
        for (keys.items) |*key| key.deinit(ctx.allocator);
        keys.deinit(ctx.allocator);
    }
    for (keys.items) |key| {
        if (!std.mem.eql(u8, key.fingerprint, policy.current_key_fingerprint)) continue;
        const name_z = try ctx.allocator.dupeSentinel(u8, std.fs.path.basename(key.path), 0);
        defer ctx.allocator.free(name_z);
        const rc = linux.openat(pinned.keys.handle, name_z.ptr, .{
            .ACCMODE = .RDONLY,
            .NONBLOCK = true,
            .NOFOLLOW = true,
            .CLOEXEC = true,
        }, 0);
        if (linux.errno(rc) != .SUCCESS) {
            return ctx.fail(InitError.FileSystem, plan.key_path, "could not open the existing official key for durability repair");
        }
        const file = std.Io.File{ .handle = @intCast(rc), .flags = .{ .nonblocking = true } };
        defer file.close(path_mod.currentIo());
        file.sync(path_mod.currentIo()) catch {
            return ctx.fail(InitError.FileSystem, plan.key_path, "the existing official key could not be made durable");
        };
        return;
    }
}

fn syncBootstrapParents(ctx: *Context, plan: *const BootstrapPlan, pinned: *const PinnedDirs, publication_visible: bool) !void {
    publish.syncDir(pinned.keys) catch {
        return ctx.fail(if (publication_visible) error.PublishedNotDurable else error.FileSystem, plan.key_dir_path, "bootstrap key directory is visible but its entries may not survive power loss; rerun store init to repair durability");
    };
    publish.syncDir(pinned.mere) catch {
        return ctx.fail(if (publication_visible) error.PublishedNotDurable else error.FileSystem, plan.config_path, "bootstrap configuration directory is visible but its entries may not survive power loss; rerun store init to repair durability");
    };

    var root_dir = path_mod.openExistingDir(ctx.root_path) catch |err| {
        return ctx.fail(if (publication_visible) error.PublishedNotDurable else mapInitFsError(err), ctx.root_path, "bootstrap root directory could not be opened for durability repair");
    };
    defer root_dir.close(path_mod.currentIo());
    publish.syncDir(root_dir) catch {
        return ctx.fail(if (publication_visible) error.PublishedNotDurable else error.FileSystem, ctx.root_path, "bootstrap directory chain is visible but may not survive power loss; rerun store init to repair durability");
    };
    syncRootParentChain(ctx) catch |err| {
        return ctx.fail(if (publication_visible) error.PublishedNotDurable else mapInitFsError(err), ctx.root_path, "bootstrap root ancestor entries could not be persisted; rerun store init to repair durability");
    };
}

fn invalidateCachedConfig(ctx: *Context) void {
    if (ctx.configuration) |*config| {
        config.deinit();
        ctx.configuration = null;
    }
}

fn setResultKeyPath(result: *InitResult, path: ?[]const u8) !void {
    const new_path = if (path) |value| try result.allocator.dupe(u8, value) else null;
    if (result.key_path) |previous| result.allocator.free(previous);
    result.key_path = new_path;
}

pub fn initialize(ctx: *Context, options: InitOptions) !InitResult {
    return initializeWithClient(ctx, options, null, official_bootstrap_policy);
}

fn initializeWithClient(
    ctx: *Context,
    options: InitOptions,
    supplied_client: ?download_mod.TransferClient,
    policy: BootstrapPolicy,
) !InitResult {
    var result = InitResult.init(ctx.allocator);
    errdefer result.deinit();

    const mere_dir_path = try std.fs.path.join(ctx.allocator, &.{ ctx.root_path, "mere" });
    defer ctx.allocator.free(mere_dir_path);
    const mere_dir_missing_before_lock = if (options.dry_run) false else !(try entryExists(mere_dir_path));

    var plan = try planBootstrap(ctx, options.no_defaults, policy);
    defer plan.deinit();
    try setResultKeyPath(&result, if (plan.needsKey()) plan.key_path else null);
    var prepared = if (options.dry_run)
        PreparedBootstrap{ .allocator = ctx.allocator }
    else
        try stageBootstrap(ctx, &plan, supplied_client, policy);
    defer prepared.deinit();

    var store_lock_acquired = false;
    if (!options.dry_run) {
        // Recheck these paths after staging, immediately before the lock call
        // that opens /mere/.lock.
        try requireRealDirectoryIfPresent(ctx, mere_dir_path);
        try requireRealDirectoryIfPresent(ctx, plan.key_dir_path);
        ctx.acquireStoreLockForMutation() catch |err| return mapInitFsError(err);
        store_lock_acquired = true;
    }
    defer {
        if (store_lock_acquired) ctx.releaseStoreLock();
    }

    if (!options.dry_run) {
        // Downloads and validation happened outside the store lock. Re-read
        // destinations now so a concurrent initializer or custom setup wins.
        var locked_plan = try planBootstrap(ctx, options.no_defaults, policy);
        defer locked_plan.deinit();
        if ((locked_plan.needsConfig() and prepared.config_path == null) or
            (locked_plan.needsKey() and prepared.key_path == null))
        {
            return InitError.BootstrapStateChanged;
        }
        const locked_key_path = try ctx.allocator.dupe(u8, locked_plan.key_path);
        ctx.allocator.free(plan.key_path);
        plan.key_path = locked_key_path;
        plan.config_action = locked_plan.config_action;
        plan.key_action = locked_plan.key_action;
        try setResultKeyPath(&result, if (plan.needsKey()) plan.key_path else null);
    }

    const specs = try getRequiredDirectories(ctx.allocator, ctx.root_path);
    defer {
        for (specs) |spec| ctx.allocator.free(spec.path);
        ctx.allocator.free(specs);
    }

    var synthesized_missing_index: ?usize = null;
    for (specs, 0..) |spec, index| {
        var check = try checkDirectory(ctx.allocator, spec);
        // Acquiring the store lock creates /mere when it was absent. Preserve
        // the pre-lock state for accurate dry-run/applied-change reporting.
        if (!options.dry_run and index == 0 and mere_dir_missing_before_lock and check.status == .ok) {
            check.status = .missing;
            synthesized_missing_index = index;
        }
        try result.checks.append(ctx.allocator, check);
        if (check.status != .ok) result.issues_found += 1;
    }

    result.config_action = plan.config_action;
    result.key_action = plan.key_action;
    if (plan.needsConfig()) result.issues_found += 1;
    if (plan.needsKey()) result.issues_found += 1;

    if (options.dry_run) return result;

    for (specs, 0..) |spec, idx| {
        const check = result.checks.items[idx];
        if (check.status != .ok) {
            // The locked check was already ok; only the report says missing.
            if (synthesized_missing_index == null or synthesized_missing_index.? != idx) try fixDirectory(spec, check);
            result.changes_applied += 1;
        }
    }

    try publishBootstrapLocked(ctx, &plan, &prepared, &result, policy);
    return result;
}

fn publishBootstrapLocked(
    ctx: *Context,
    plan: *const BootstrapPlan,
    prepared: *const PreparedBootstrap,
    result: *InitResult,
    policy: BootstrapPolicy,
) !void {
    if (ctx.store_lock_depth == 0) {
        ctx.setDiagnosticContext("store init", "bootstrap publication requires the store mutation lock");
        return InitError.FileSystem;
    }
    if (plan.config_action == .skipped and plan.key_action == .skipped) return;

    // Every step below acts on these descriptors, never on a re-resolved
    // pathname, so a rename of mere/ or keys/ cannot redirect publication.
    var pinned = try openPinnedDirs(ctx, plan);
    defer pinned.close();
    const config_proc_path = try std.fs.path.join(ctx.allocator, &.{ pinned.merePath(), "config.kdl" });
    defer ctx.allocator.free(config_proc_path);

    if (plan.needsKey()) {
        const key_source = prepared.key_path orelse return InitError.BootstrapStateChanged;
        const outcome = try publishBootstrapFile(ctx, pinned.keys, std.fs.path.basename(plan.key_path), key_source, plan.key_path, policy.key_max_bytes);
        if (outcome == .published) {
            result.key_action = .installed;
            result.changes_applied += 1;
        } else {
            result.key_action = .already_present;
        }
        if (!try rootHasFingerprint(ctx.allocator, pinned.keysPath(), policy.current_key_fingerprint)) {
            ctx.setDiagnosticContext(plan.key_path, "a conflicting file appeared during setup; the existing file was preserved");
            return InitError.KeyConflict;
        }
    }
    if (result.key_action == .installed) try syncBootstrapParents(ctx, plan, &pinned, true);

    if (!try entryExists(config_proc_path)) {
        if (!plan.needsConfig()) {
            if (plan.config_action == .skipped) return;
            return InitError.BootstrapStateChanged;
        }
        const config_source = prepared.config_path orelse return InitError.BootstrapStateChanged;
        if (!try rootHasFingerprint(ctx.allocator, pinned.keysPath(), policy.current_key_fingerprint)) {
            ctx.setDiagnosticContext(plan.key_path, "the current official key must be installed and verified before its repository config");
            return InitError.KeyConflict;
        }
        if (result.key_action != .installed) {
            try syncExistingKeyFile(ctx, &pinned, plan, policy);
            try syncBootstrapParents(ctx, plan, &pinned, false);
        }
        const outcome = publishBootstrapFile(ctx, pinned.mere, "config.kdl", config_source, plan.config_path, policy.config_max_bytes) catch |err| {
            if (err == error.PublishedNotDurable) invalidateCachedConfig(ctx);
            return err;
        };
        if (outcome == .published) {
            result.config_action = .installed;
            result.changes_applied += 1;
            invalidateCachedConfig(ctx);
            return;
        }
    }

    // A config that appeared during publication is never replaced. If it
    // explicitly trusts the official signer, ensure that signer is available
    // from the selected root rather than relying on a key in HOME.
    try requireRegularConfigFile(ctx, config_proc_path);
    var existing_config = try config_mod.readConfigFileNonblocking(ctx, config_proc_path, ctx.allocator);
    defer existing_config.deinit();
    if (configUsesOfficialKey(&existing_config, policy)) {
        const has_required_key = if (configTrustsFingerprint(&existing_config, policy.current_key_fingerprint))
            try rootHasFingerprint(ctx.allocator, pinned.keysPath(), policy.current_key_fingerprint)
        else
            try rootHasKeyForConfig(ctx.allocator, pinned.keysPath(), &existing_config, policy);
        if (!has_required_key) {
            ctx.setDiagnosticContext(plan.config_path, "configuration trusts an approved key, but no matching key is present in the selected root");
            return InitError.BootstrapStateChanged;
        }
        if (result.key_action != .installed) {
            try syncExistingKeyFile(ctx, &pinned, plan, policy);
            try syncBootstrapParents(ctx, plan, &pinned, false);
        }
        result.config_action = .already_present;
    } else {
        result.config_action = .preserved;
    }
    invalidateCachedConfig(ctx);
}

// Tests
test "getRequiredDirectories returns correct paths" {
    const testing = std.testing;

    const dirs = try getRequiredDirectories(testing.allocator, "/test");
    defer {
        for (dirs) |dir| {
            testing.allocator.free(dir.path);
        }
        testing.allocator.free(dirs);
    }

    try testing.expect(dirs.len == 18);

    try testing.expectEqualStrings("/test/mere", dirs[0].path);
    try testing.expectEqual(@as(u32, 0o755), dirs[0].mode);

    try testing.expectEqualStrings("/test/mere/keys", dirs[1].path);
    try testing.expectEqual(@as(u32, 0o755), dirs[1].mode);

    try testing.expectEqualStrings("/test/mere/store", dirs[2].path);
    try testing.expectEqual(@as(u32, 0o1777), dirs[2].mode);

    try testing.expectEqualStrings("/test/mere/store/.incoming", dirs[3].path);
    try testing.expectEqual(@as(u32, 0o1777), dirs[3].mode);

    try testing.expectEqualStrings("/test/mere/dev", dirs[4].path);
    try testing.expectEqual(@as(u32, 0o755), dirs[4].mode);

    try testing.expectEqualStrings("/test/mere/dev/build", dirs[5].path);
    try testing.expectEqual(@as(u32, 0o1777), dirs[5].mode);

    try testing.expectEqualStrings("/test/mere/dev/outputs", dirs[6].path);
    try testing.expectEqual(@as(u32, 0o1777), dirs[6].mode);

    try testing.expectEqualStrings("/test/mere/dev/repo", dirs[7].path);
    try testing.expectEqual(@as(u32, 0o1777), dirs[7].mode);

    try testing.expectEqualStrings("/test/mere/dev/cache", dirs[8].path);
    try testing.expectEqual(@as(u32, 0o1777), dirs[8].mode);

    try testing.expectEqualStrings("/test/mere/dev/cache/sources", dirs[9].path);
    try testing.expectEqual(@as(u32, 0o1777), dirs[9].mode);

    try testing.expectEqualStrings("/test/mere/dev/cache/build", dirs[10].path);
    try testing.expectEqual(@as(u32, 0o1777), dirs[10].mode);

    try testing.expectEqualStrings("/test/mere/cache", dirs[11].path);
    try testing.expectEqual(@as(u32, 0o1777), dirs[11].mode);

    try testing.expectEqualStrings("/test/mere/cache/repos", dirs[12].path);
    try testing.expectEqual(@as(u32, 0o1777), dirs[12].mode);

    try testing.expectEqualStrings("/test/mere/cache/packages", dirs[13].path);
    try testing.expectEqual(@as(u32, 0o1777), dirs[13].mode);

    try testing.expectEqualStrings("/test/mere/profiles", dirs[14].path);
    try testing.expectEqual(@as(u32, 0o1777), dirs[14].mode);

    try testing.expectEqualStrings("/test/mere/profiles/system", dirs[15].path);
    try testing.expectEqual(@as(u32, 0o755), dirs[15].mode);

    try testing.expectEqualStrings("/test/mere/gc-roots", dirs[16].path);
    try testing.expectEqual(@as(u32, 0o755), dirs[16].mode);

    try testing.expectEqualStrings("/test/mere/gc-roots/profiles", dirs[17].path);
    try testing.expectEqual(@as(u32, 0o1777), dirs[2].mode);
    try testing.expectEqual(@as(u32, 0o755), dirs[17].mode);
}

test "isRoot checks uid correctly" {
    // Just verify the function works without error
    _ = isRoot();
}

test "InitResult initialization and cleanup" {
    const testing = std.testing;

    var result = InitResult.init(testing.allocator);
    defer result.deinit();

    try testing.expect(result.checks.items.len == 0);
    try testing.expect(result.changes_applied == 0);
    try testing.expect(result.issues_found == 0);
}

test "init mapInitFsError preserves actionable classes" {
    try std.testing.expectEqual(InitError.PermissionDenied, mapInitFsError(error.AccessDenied));
    try std.testing.expectEqual(InitError.OutOfMemory, mapInitFsError(error.OutOfMemory));
    try std.testing.expectEqual(InitError.InvalidInput, mapInitFsError(error.BadPathName));
    try std.testing.expectEqual(InitError.FileSystem, mapInitFsError(error.InputOutput));
}

const InitTestTransfer = struct {
    allocator: std.mem.Allocator,
    policy: BootstrapPolicy,
    config_bytes: []const u8,
    key_source_path: []const u8,
    race_config_path: ?[]const u8 = null,
    race_config_bytes: ?[]const u8 = null,
    race_key_path: ?[]const u8 = null,
    race_key_source_path: ?[]const u8 = null,
    remove_key_path: ?[]const u8 = null,
    race_config_written: bool = false,
    calls: usize = 0,

    fn client(self: *InitTestTransfer) download_mod.TransferClient {
        return .{ .ptr = self, .vtable = &.{ .download_file = downloadFile } };
    }

    fn downloadFile(
        ptr: *anyopaque,
        ctx: *Context,
        url: [:0]const u8,
        destination: []const u8,
        options: download_mod.DownloadOptions,
        download_id: u64,
        subject: @import("mere.zig").ui.Subject,
    ) anyerror!u64 {
        _ = ctx;
        _ = download_id;
        _ = subject;
        const self: *InitTestTransfer = @ptrCast(@alignCast(ptr));
        if (!options.https_only or options.timeout != 15 or options.total_timeout_seconds == null or options.total_timeout_seconds.? != 60 or options.allow_resume or options.max_bytes == null) {
            return error.InvalidDownloadOptions;
        }
        self.calls += 1;

        const url_text = std.mem.sliceTo(url, 0);
        var bytes: []const u8 = undefined;
        var owned_bytes: ?[]u8 = null;
        defer if (owned_bytes) |owned| self.allocator.free(owned);
        if (std.mem.eql(u8, url_text, std.mem.sliceTo(self.policy.config_url, 0))) {
            if (options.max_bytes.? != self.policy.config_max_bytes) return error.InvalidDownloadOptions;
            bytes = self.config_bytes;
            if (!self.race_config_written) {
                if (self.race_config_path) |race_path| {
                    const race_bytes = self.race_config_bytes orelse return error.MissingRaceFixture;
                    const parent_path = std.fs.path.dirname(race_path) orelse return error.InvalidRacePath;
                    try path_mod.ensureDirExists(parent_path);
                    const race_file = try std.Io.Dir.createFileAbsolute(path_mod.currentIo(), race_path, .{ .exclusive = true });
                    defer race_file.close(path_mod.currentIo());
                    try race_file.writeStreamingAll(path_mod.currentIo(), race_bytes);
                }
                if (self.race_key_path) |race_path| {
                    const source_path = self.race_key_source_path orelse return error.MissingRaceFixture;
                    const source = try std.Io.Dir.openFileAbsolute(path_mod.currentIo(), source_path, .{});
                    defer source.close(path_mod.currentIo());
                    const stat = try source.stat(path_mod.currentIo());
                    const race_bytes = try self.allocator.alloc(u8, stat.size);
                    defer self.allocator.free(race_bytes);
                    const bytes_read = try source.readPositionalAll(path_mod.currentIo(), race_bytes, 0);
                    if (@as(u64, @intCast(bytes_read)) != stat.size) return error.ShortFixtureRead;
                    const parent_path = std.fs.path.dirname(race_path) orelse return error.InvalidRacePath;
                    try path_mod.ensureDirExists(parent_path);
                    const race_file = try std.Io.Dir.createFileAbsolute(path_mod.currentIo(), race_path, .{ .exclusive = true });
                    defer race_file.close(path_mod.currentIo());
                    try race_file.writeStreamingAll(path_mod.currentIo(), race_bytes);
                }
                if (self.remove_key_path) |remove_path| {
                    try std.Io.Dir.deleteFileAbsolute(path_mod.currentIo(), remove_path);
                }
                self.race_config_written = true;
            }
        } else if (std.mem.eql(u8, url_text, std.mem.sliceTo(self.policy.key_url, 0))) {
            if (options.max_bytes.? != self.policy.key_max_bytes) return error.InvalidDownloadOptions;
            const source = try std.Io.Dir.openFileAbsolute(path_mod.currentIo(), self.key_source_path, .{});
            defer source.close(path_mod.currentIo());
            const stat = try source.stat(path_mod.currentIo());
            owned_bytes = try self.allocator.alloc(u8, stat.size);
            const bytes_read = try source.readPositionalAll(path_mod.currentIo(), owned_bytes.?, 0);
            if (@as(u64, @intCast(bytes_read)) != stat.size) return error.ShortFixtureRead;
            bytes = owned_bytes.?;
        } else {
            return error.UnexpectedBootstrapUrl;
        }

        if (bytes.len > options.max_bytes.?) return error.FixtureExceedsBound;
        const file = try std.Io.Dir.createFileAbsolute(path_mod.currentIo(), destination, .{ .exclusive = true });
        defer file.close(path_mod.currentIo());
        try file.writeStreamingAll(path_mod.currentIo(), bytes);
        return bytes.len;
    }
};

fn testBootstrapPolicy(
    fingerprints: []const []const u8,
    repo_url: []const u8,
) BootstrapPolicy {
    return .{
        .config_url = "https://bootstrap.test/config.kdl",
        .key_url = "https://bootstrap.test/mere.pub",
        .repo_url = repo_url,
        .current_key_fingerprint = if (fingerprints.len > 0) fingerprints[fingerprints.len - 1] else "",
        .approved_fingerprints = fingerprints,
        .config_max_bytes = 16 * 1024,
        .key_max_bytes = sign_io.public_key_file_size,
    };
}

fn testBootstrapConfig(allocator: std.mem.Allocator, repo_url: []const u8, fingerprint: []const u8) ![]u8 {
    return try allocator.print(
        \\repo "mere" {{
        \\    url "{s}"
        \\    trusted-fingerprints "{s}"
        \\}}
    , .{ repo_url, fingerprint });
}

test "store init installs the approved key before the official config and does not fetch on rerun" {
    const testing = std.testing;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(path_mod.currentIo(), &root_buf);
    const root = try std.fs.path.join(testing.allocator, &.{ root_buf[0..root_len], "root" });
    defer testing.allocator.free(root);
    var ctx = Context.init(testing.allocator, root);
    defer ctx.deinit();

    var keypair = try sign_mod.generateKeyPair();
    defer keypair.secret_key.deinit();
    const fingerprint = try keypair.public_key.fingerprint(testing.allocator);
    defer testing.allocator.free(fingerprint);
    const fingerprints = [_][]const u8{fingerprint};
    const repo_url = "https://bootstrap.test/mere";
    const policy = testBootstrapPolicy(&fingerprints, repo_url);
    const config_bytes = try testBootstrapConfig(testing.allocator, repo_url, fingerprint);
    defer testing.allocator.free(config_bytes);

    const key_source_path = try std.fs.path.join(testing.allocator, &.{ root_buf[0..root_len], "fixture.pub" });
    defer testing.allocator.free(key_source_path);
    try keypair.public_key.saveToFile(&ctx, key_source_path);

    // A matching HOME key must not satisfy bootstrap for a separate selected root.
    const home_key_path = try std.fs.path.join(testing.allocator, &.{ root_buf[0..root_len], "home", ".mere", "keys", "mere.pub" });
    defer testing.allocator.free(home_key_path);
    try path_mod.ensureParent(home_key_path);
    try keypair.public_key.saveToFile(&ctx, home_key_path);

    const home_path = try std.fs.path.join(testing.allocator, &.{ root_buf[0..root_len], "home" });
    defer testing.allocator.free(home_path);
    ctx.home_dir = home_path;
    const cached_before = try ctx.getConfig();
    try testing.expectEqual(@as(usize, 0), cached_before.repos.items.len);

    var transfer = InitTestTransfer{
        .allocator = testing.allocator,
        .policy = policy,
        .config_bytes = config_bytes,
        .key_source_path = key_source_path,
    };
    const previous_umask = std.c.umask(0o077);
    defer _ = std.c.umask(previous_umask);
    const client = transfer.client();
    var result = try initializeWithClient(&ctx, .{}, client, policy);
    defer result.deinit();
    try testing.expectEqual(@as(usize, 2), transfer.calls);
    try testing.expectEqual(SetupAction.installed, result.key_action);
    try testing.expectEqual(SetupAction.installed, result.config_action);

    const installed_key_path = try std.fs.path.join(testing.allocator, &.{ root, "mere", "keys", "mere.pub" });
    defer testing.allocator.free(installed_key_path);
    const installed_key = try sign_mod.PublicKey.loadFromFile(installed_key_path);
    const installed_fingerprint = try installed_key.fingerprint(testing.allocator);
    defer testing.allocator.free(installed_fingerprint);
    try testing.expectEqualStrings(fingerprint, installed_fingerprint);
    const installed_config_path = try config_mod.getSystemConfigPath(&ctx);
    defer ctx.allocator.free(installed_config_path);
    const config_stat = try std.Io.Dir.cwd().statFile(path_mod.currentIo(), installed_config_path, .{ .follow_symlinks = false });
    const key_stat = try std.Io.Dir.cwd().statFile(path_mod.currentIo(), installed_key_path, .{ .follow_symlinks = false });
    try testing.expectEqual(@as(u32, 0o644), @as(u32, @intCast(config_stat.permissions.toMode() & 0o777)));
    try testing.expectEqual(@as(u32, 0o644), @as(u32, @intCast(key_stat.permissions.toMode() & 0o777)));
    const reloaded_config = try ctx.getConfig();
    try testing.expectEqual(@as(usize, 1), reloaded_config.repos.items.len);
    try testing.expectEqualStrings(fingerprint, reloaded_config.repos.items[0].trusted_fingerprints.items[0]);

    var rerun = try initializeWithClient(&ctx, .{}, client, policy);
    defer rerun.deinit();
    try testing.expectEqual(@as(usize, 2), transfer.calls);
    try testing.expectEqual(SetupAction.already_present, rerun.config_action);
    try testing.expectEqual(SetupAction.already_present, rerun.key_action);
}

test "store init dry-run is network-free and reports default artifacts" {
    const testing = std.testing;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(path_mod.currentIo(), &root_buf);

    const fingerprints = [_][]const u8{"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"};
    const policy = testBootstrapPolicy(&fingerprints, "https://bootstrap.test/mere");
    var ctx = Context.init(testing.allocator, root_buf[0..root_len]);
    defer ctx.deinit();
    var transfer = InitTestTransfer{
        .allocator = testing.allocator,
        .policy = policy,
        .config_bytes = "",
        .key_source_path = "",
    };

    var result = try initializeWithClient(&ctx, .{ .dry_run = true }, transfer.client(), policy);
    defer result.deinit();
    try testing.expectEqual(@as(usize, 0), transfer.calls);
    try testing.expectEqual(SetupAction.would_install, result.config_action);
    try testing.expectEqual(SetupAction.would_install, result.key_action);
    const config_path = try config_mod.getSystemConfigPath(&ctx);
    defer ctx.allocator.free(config_path);
    try testing.expect(!(try entryExists(config_path)));
}

test "store init preserves custom config and does not fetch defaults" {
    const testing = std.testing;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(path_mod.currentIo(), &root_buf);

    const fingerprints = [_][]const u8{"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"};
    const policy = testBootstrapPolicy(&fingerprints, "https://bootstrap.test/mere");
    var ctx = Context.init(testing.allocator, root_buf[0..root_len]);
    defer ctx.deinit();
    const config_path = try config_mod.getSystemConfigPath(&ctx);
    defer ctx.allocator.free(config_path);
    try path_mod.ensureParent(config_path);
    const custom_config =
        \\repo "custom" {
        \\    url "https://custom.example/repo"
        \\    trusted-fingerprints "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
        \\}
    ;
    const custom_file = try std.Io.Dir.createFileAbsolute(path_mod.currentIo(), config_path, .{});
    defer custom_file.close(path_mod.currentIo());
    try custom_file.writeStreamingAll(path_mod.currentIo(), custom_config);

    var transfer = InitTestTransfer{
        .allocator = testing.allocator,
        .policy = policy,
        .config_bytes = "",
        .key_source_path = "",
    };
    var result = try initializeWithClient(&ctx, .{}, transfer.client(), policy);
    defer result.deinit();
    try testing.expectEqual(@as(usize, 0), transfer.calls);
    try testing.expectEqual(SetupAction.preserved, result.config_action);
    try testing.expectEqual(SetupAction.skipped, result.key_action);
    const readback_file = try std.Io.Dir.openFileAbsolute(path_mod.currentIo(), config_path, .{});
    defer readback_file.close(path_mod.currentIo());
    const readback_stat = try readback_file.stat(path_mod.currentIo());
    const readback_bytes = try testing.allocator.alloc(u8, readback_stat.size);
    defer testing.allocator.free(readback_bytes);
    const readback_size = try readback_file.readPositionalAll(path_mod.currentIo(), readback_bytes, 0);
    try testing.expectEqual(custom_config.len, readback_size);
    try testing.expectEqualSlices(u8, custom_config, readback_bytes);
}

test "store init rejects an unapproved bootstrap config before creating the root layout" {
    const testing = std.testing;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(path_mod.currentIo(), &root_buf);

    const approved = [_][]const u8{"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"};
    const policy = testBootstrapPolicy(&approved, "https://bootstrap.test/mere");
    const unapproved = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";
    const config_bytes = try testBootstrapConfig(testing.allocator, policy.repo_url, unapproved);
    defer testing.allocator.free(config_bytes);
    var ctx = Context.init(testing.allocator, root_buf[0..root_len]);
    defer ctx.deinit();
    var transfer = InitTestTransfer{
        .allocator = testing.allocator,
        .policy = policy,
        .config_bytes = config_bytes,
        .key_source_path = "",
    };
    try testing.expectError(InitError.InvalidOfficialConfig, initializeWithClient(&ctx, .{}, transfer.client(), policy));
    try testing.expectEqual(@as(usize, 1), transfer.calls);
    const system_config_path = try config_mod.getSystemConfigPath(&ctx);
    defer ctx.allocator.free(system_config_path);
    try testing.expect(!(try entryExists(system_config_path)));
}

test "store init --no-defaults creates layout without network bootstrap" {
    const testing = std.testing;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(path_mod.currentIo(), &root_buf);
    const fingerprints = [_][]const u8{"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"};
    const policy = testBootstrapPolicy(&fingerprints, "https://bootstrap.test/mere");
    var ctx = Context.init(testing.allocator, root_buf[0..root_len]);
    defer ctx.deinit();
    var transfer = InitTestTransfer{
        .allocator = testing.allocator,
        .policy = policy,
        .config_bytes = "",
        .key_source_path = "",
    };

    var result = try initializeWithClient(&ctx, .{ .no_defaults = true }, transfer.client(), policy);
    defer result.deinit();
    try testing.expectEqual(@as(usize, 0), transfer.calls);
    try testing.expectEqual(SetupAction.skipped, result.config_action);
    try testing.expectEqual(SetupAction.skipped, result.key_action);
    const config_path = try config_mod.getSystemConfigPath(&ctx);
    defer ctx.allocator.free(config_path);
    try testing.expect(!(try entryExists(config_path)));
}

test "store init keeps a concurrently-created custom config and does not publish defaults" {
    const testing = std.testing;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(path_mod.currentIo(), &root_buf);
    const root = try std.fs.path.join(testing.allocator, &.{ root_buf[0..root_len], "root" });
    defer testing.allocator.free(root);
    var ctx = Context.init(testing.allocator, root);
    defer ctx.deinit();
    try path_mod.ensureDirExists(root);

    var keypair = try sign_mod.generateKeyPair();
    defer keypair.secret_key.deinit();
    const fingerprint = try keypair.public_key.fingerprint(testing.allocator);
    defer testing.allocator.free(fingerprint);
    const fingerprints = [_][]const u8{fingerprint};
    const repo_url = "https://bootstrap.test/mere";
    const policy = testBootstrapPolicy(&fingerprints, repo_url);
    const default_config = try testBootstrapConfig(testing.allocator, repo_url, fingerprint);
    defer testing.allocator.free(default_config);
    const custom_config = try testBootstrapConfig(testing.allocator, repo_url, "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb");
    defer testing.allocator.free(custom_config);
    const key_source_path = try std.fs.path.join(testing.allocator, &.{ root, "fixture.pub" });
    defer testing.allocator.free(key_source_path);
    try keypair.public_key.saveToFile(&ctx, key_source_path);

    const config_path = try config_mod.getSystemConfigPath(&ctx);
    defer ctx.allocator.free(config_path);
    var transfer = InitTestTransfer{
        .allocator = testing.allocator,
        .policy = policy,
        .config_bytes = default_config,
        .key_source_path = key_source_path,
        .race_config_path = config_path,
        .race_config_bytes = custom_config,
    };
    var result = try initializeWithClient(&ctx, .{}, transfer.client(), policy);
    defer result.deinit();

    try testing.expectEqual(@as(usize, 2), transfer.calls);
    try testing.expectEqual(SetupAction.preserved, result.config_action);
    try testing.expectEqual(SetupAction.skipped, result.key_action);
    const key_path = try std.fs.path.join(testing.allocator, &.{ root, "mere", "keys", "mere.pub" });
    defer testing.allocator.free(key_path);
    try testing.expect(!(try entryExists(key_path)));

    const config_file = try std.Io.Dir.openFileAbsolute(path_mod.currentIo(), config_path, .{});
    defer config_file.close(path_mod.currentIo());
    const config_stat = try config_file.stat(path_mod.currentIo());
    const config_readback = try testing.allocator.alloc(u8, config_stat.size);
    defer testing.allocator.free(config_readback);
    const config_read = try config_file.readPositionalAll(path_mod.currentIo(), config_readback, 0);
    try testing.expectEqual(custom_config.len, config_read);
    try testing.expectEqualSlices(u8, custom_config, config_readback);
}

test "store init rejects a public key whose fingerprint differs from the release pin" {
    const testing = std.testing;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(path_mod.currentIo(), &root_buf);
    const root = try std.fs.path.join(testing.allocator, &.{ root_buf[0..root_len], "root" });
    defer testing.allocator.free(root);
    var ctx = Context.init(testing.allocator, root);
    defer ctx.deinit();
    try path_mod.ensureDirExists(root);

    var keypair = try sign_mod.generateKeyPair();
    defer keypair.secret_key.deinit();
    const key_fingerprint = try keypair.public_key.fingerprint(testing.allocator);
    defer testing.allocator.free(key_fingerprint);
    const key_source_path = try std.fs.path.join(testing.allocator, &.{ root, "fixture.pub" });
    defer testing.allocator.free(key_source_path);
    try keypair.public_key.saveToFile(&ctx, key_source_path);

    const pinned_fingerprint = if (std.mem.eql(u8, key_fingerprint, "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"))
        "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
    else
        "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    const fingerprints = [_][]const u8{pinned_fingerprint};
    const repo_url = "https://bootstrap.test/mere";
    const policy = testBootstrapPolicy(&fingerprints, repo_url);
    const config_bytes = try testBootstrapConfig(testing.allocator, repo_url, pinned_fingerprint);
    defer testing.allocator.free(config_bytes);
    var transfer = InitTestTransfer{
        .allocator = testing.allocator,
        .policy = policy,
        .config_bytes = config_bytes,
        .key_source_path = key_source_path,
    };

    try testing.expectError(InitError.UntrustedOfficialKey, initializeWithClient(&ctx, .{}, transfer.client(), policy));
    try testing.expectEqual(@as(usize, 2), transfer.calls);
    const config_path = try config_mod.getSystemConfigPath(&ctx);
    defer ctx.allocator.free(config_path);
    try testing.expect(!(try entryExists(config_path)));
}

test "store init rechecks and preserves a custom mere.pub that appears during staging" {
    const testing = std.testing;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(path_mod.currentIo(), &root_buf);
    const root = try std.fs.path.join(testing.allocator, &.{ root_buf[0..root_len], "root" });
    defer testing.allocator.free(root);
    var ctx = Context.init(testing.allocator, root);
    defer ctx.deinit();
    try path_mod.ensureDirExists(root);

    var custom_keypair = try sign_mod.generateKeyPair();
    defer custom_keypair.secret_key.deinit();
    const custom_fingerprint = try custom_keypair.public_key.fingerprint(testing.allocator);
    defer testing.allocator.free(custom_fingerprint);
    var official_keypair = try sign_mod.generateKeyPair();
    defer official_keypair.secret_key.deinit();
    const official_fingerprint = try official_keypair.public_key.fingerprint(testing.allocator);
    defer testing.allocator.free(official_fingerprint);
    try testing.expect(!std.mem.eql(u8, custom_fingerprint, official_fingerprint));

    const key_dir = try std.fs.path.join(testing.allocator, &.{ root, "mere", "keys" });
    defer testing.allocator.free(key_dir);
    try path_mod.ensureDirExists(key_dir);
    const custom_key_path = try std.fs.path.join(testing.allocator, &.{ key_dir, "mere.pub" });
    defer testing.allocator.free(custom_key_path);
    const custom_key_source = try std.fs.path.join(testing.allocator, &.{ root, "custom-fixture.pub" });
    defer testing.allocator.free(custom_key_source);
    try custom_keypair.public_key.saveToFile(&ctx, custom_key_source);
    const official_key_source = try std.fs.path.join(testing.allocator, &.{ root, "official-fixture.pub" });
    defer testing.allocator.free(official_key_source);
    try official_keypair.public_key.saveToFile(&ctx, official_key_source);

    const fingerprints = [_][]const u8{official_fingerprint};
    const repo_url = "https://bootstrap.test/mere";
    const policy = testBootstrapPolicy(&fingerprints, repo_url);
    const config_bytes = try testBootstrapConfig(testing.allocator, repo_url, official_fingerprint);
    defer testing.allocator.free(config_bytes);
    var transfer = InitTestTransfer{
        .allocator = testing.allocator,
        .policy = policy,
        .config_bytes = config_bytes,
        .key_source_path = official_key_source,
        .race_key_path = custom_key_path,
        .race_key_source_path = custom_key_source,
    };
    var result = try initializeWithClient(&ctx, .{}, transfer.client(), policy);
    defer result.deinit();

    const alternate_name = try testing.allocator.print("mere-{s}.pub", .{official_fingerprint[0..16]});
    defer testing.allocator.free(alternate_name);
    const alternate_path = try std.fs.path.join(testing.allocator, &.{ key_dir, alternate_name });
    defer testing.allocator.free(alternate_path);
    try testing.expectEqualStrings(alternate_path, result.key_path.?);
    try testing.expectEqual(@as(usize, 2), transfer.calls);

    const preserved_key = try sign_mod.PublicKey.loadFromFile(custom_key_path);
    const preserved_fingerprint = try preserved_key.fingerprint(testing.allocator);
    defer testing.allocator.free(preserved_fingerprint);
    try testing.expectEqualStrings(custom_fingerprint, preserved_fingerprint);
    const installed_key = try sign_mod.PublicKey.loadFromFile(alternate_path);
    const installed_fingerprint = try installed_key.fingerprint(testing.allocator);
    defer testing.allocator.free(installed_fingerprint);
    try testing.expectEqualStrings(official_fingerprint, installed_fingerprint);
}

test "store init refuses when both key destinations hold other keys and preserves them" {
    const testing = std.testing;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(path_mod.currentIo(), &root_buf);
    const root = try std.fs.path.join(testing.allocator, &.{ root_buf[0..root_len], "root" });
    defer testing.allocator.free(root);
    var ctx = Context.init(testing.allocator, root);
    defer ctx.deinit();

    var official_keypair = try sign_mod.generateKeyPair();
    defer official_keypair.secret_key.deinit();
    const official_fingerprint = try official_keypair.public_key.fingerprint(testing.allocator);
    defer testing.allocator.free(official_fingerprint);
    var other_keypair = try sign_mod.generateKeyPair();
    defer other_keypair.secret_key.deinit();

    const key_dir = try std.fs.path.join(testing.allocator, &.{ root, "mere", "keys" });
    defer testing.allocator.free(key_dir);
    try path_mod.ensureDirExists(key_dir);
    const default_path = try std.fs.path.join(testing.allocator, &.{ key_dir, "mere.pub" });
    defer testing.allocator.free(default_path);
    const alternate_name = try testing.allocator.print("mere-{s}.pub", .{official_fingerprint[0..16]});
    defer testing.allocator.free(alternate_name);
    const alternate_path = try std.fs.path.join(testing.allocator, &.{ key_dir, alternate_name });
    defer testing.allocator.free(alternate_path);
    try other_keypair.public_key.saveToFile(&ctx, default_path);
    var third_keypair = try sign_mod.generateKeyPair();
    defer third_keypair.secret_key.deinit();
    try third_keypair.public_key.saveToFile(&ctx, alternate_path);

    const fingerprints = [_][]const u8{official_fingerprint};
    const policy = testBootstrapPolicy(&fingerprints, "https://bootstrap.test/mere");
    var transfer = InitTestTransfer{
        .allocator = testing.allocator,
        .policy = policy,
        .config_bytes = "",
        .key_source_path = "",
    };
    const before_default = try std.Io.Dir.readFileAlloc(std.Io.Dir.cwd(), path_mod.currentIo(), default_path, testing.allocator, .limited(1024));
    defer testing.allocator.free(before_default);
    const before_alternate = try std.Io.Dir.readFileAlloc(std.Io.Dir.cwd(), path_mod.currentIo(), alternate_path, testing.allocator, .limited(1024));
    defer testing.allocator.free(before_alternate);

    try testing.expectError(InitError.KeyConflict, initializeWithClient(&ctx, .{}, transfer.client(), policy));
    try testing.expectEqual(@as(usize, 0), transfer.calls);
    const config_path = try config_mod.getSystemConfigPath(&ctx);
    defer ctx.allocator.free(config_path);
    try testing.expect(!(try entryExists(config_path)));
    const after_default = try std.Io.Dir.readFileAlloc(std.Io.Dir.cwd(), path_mod.currentIo(), default_path, testing.allocator, .limited(1024));
    defer testing.allocator.free(after_default);
    const after_alternate = try std.Io.Dir.readFileAlloc(std.Io.Dir.cwd(), path_mod.currentIo(), alternate_path, testing.allocator, .limited(1024));
    defer testing.allocator.free(after_alternate);
    try testing.expectEqualSlices(u8, before_default, after_default);
    try testing.expectEqualSlices(u8, before_alternate, after_alternate);
}

test "store init rechecks and refuses to finish if the current key disappears during staging" {
    const testing = std.testing;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(path_mod.currentIo(), &root_buf);
    const root = try std.fs.path.join(testing.allocator, &.{ root_buf[0..root_len], "root" });
    defer testing.allocator.free(root);
    var ctx = Context.init(testing.allocator, root);
    defer ctx.deinit();
    try path_mod.ensureDirExists(root);

    var keypair = try sign_mod.generateKeyPair();
    defer keypair.secret_key.deinit();
    const fingerprint = try keypair.public_key.fingerprint(testing.allocator);
    defer testing.allocator.free(fingerprint);
    const fingerprints = [_][]const u8{fingerprint};
    const repo_url = "https://bootstrap.test/mere";
    const policy = testBootstrapPolicy(&fingerprints, repo_url);
    const config_bytes = try testBootstrapConfig(testing.allocator, repo_url, fingerprint);
    defer testing.allocator.free(config_bytes);
    const key_path = try std.fs.path.join(testing.allocator, &.{ root, "mere", "keys", "mere.pub" });
    defer testing.allocator.free(key_path);
    try path_mod.ensureParent(key_path);
    try keypair.public_key.saveToFile(&ctx, key_path);

    var transfer = InitTestTransfer{
        .allocator = testing.allocator,
        .policy = policy,
        .config_bytes = config_bytes,
        .key_source_path = "",
        .remove_key_path = key_path,
    };
    try testing.expectError(InitError.BootstrapStateChanged, initializeWithClient(&ctx, .{}, transfer.client(), policy));
    try testing.expectEqual(@as(usize, 1), transfer.calls);
    const config_path = try config_mod.getSystemConfigPath(&ctx);
    defer ctx.allocator.free(config_path);
    try testing.expect(!(try entryExists(config_path)));
    try testing.expect(!(try entryExists(key_path)));
}

test "store init installs the current rotated key beside an approved older key" {
    const testing = std.testing;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(path_mod.currentIo(), &root_buf);
    const root = try std.fs.path.join(testing.allocator, &.{ root_buf[0..root_len], "root" });
    defer testing.allocator.free(root);
    var ctx = Context.init(testing.allocator, root);
    defer ctx.deinit();
    try path_mod.ensureDirExists(root);

    var old_keypair = try sign_mod.generateKeyPair();
    defer old_keypair.secret_key.deinit();
    const old_fingerprint = try old_keypair.public_key.fingerprint(testing.allocator);
    defer testing.allocator.free(old_fingerprint);
    var current_keypair = try sign_mod.generateKeyPair();
    defer current_keypair.secret_key.deinit();
    const current_fingerprint = try current_keypair.public_key.fingerprint(testing.allocator);
    defer testing.allocator.free(current_fingerprint);
    try testing.expect(!std.mem.eql(u8, old_fingerprint, current_fingerprint));

    const key_dir = try std.fs.path.join(testing.allocator, &.{ root, "mere", "keys" });
    defer testing.allocator.free(key_dir);
    try path_mod.ensureDirExists(key_dir);
    const old_key_path = try std.fs.path.join(testing.allocator, &.{ key_dir, "mere.pub" });
    defer testing.allocator.free(old_key_path);
    try old_keypair.public_key.saveToFile(&ctx, old_key_path);
    const current_key_source = try std.fs.path.join(testing.allocator, &.{ root, "current-fixture.pub" });
    defer testing.allocator.free(current_key_source);
    try current_keypair.public_key.saveToFile(&ctx, current_key_source);

    const approved = [_][]const u8{ old_fingerprint, current_fingerprint };
    const repo_url = "https://bootstrap.test/mere";
    const policy = testBootstrapPolicy(&approved, repo_url);
    const config_bytes = try testing.allocator.print(
        \\repo "mere" {{
        \\    url "{s}"
        \\    trusted-fingerprints "{s}" "{s}"
        \\}}
    , .{ repo_url, old_fingerprint, current_fingerprint });
    defer testing.allocator.free(config_bytes);

    var transfer = InitTestTransfer{
        .allocator = testing.allocator,
        .policy = policy,
        .config_bytes = config_bytes,
        .key_source_path = current_key_source,
    };
    var result = try initializeWithClient(&ctx, .{}, transfer.client(), policy);
    defer result.deinit();

    const alternate_name = try testing.allocator.print("mere-{s}.pub", .{current_fingerprint[0..16]});
    defer testing.allocator.free(alternate_name);
    const alternate_path = try std.fs.path.join(testing.allocator, &.{ key_dir, alternate_name });
    defer testing.allocator.free(alternate_path);
    try testing.expectEqualStrings(alternate_path, result.key_path.?);
    try testing.expectEqual(SetupAction.installed, result.key_action);

    const preserved_old_key = try sign_mod.PublicKey.loadFromFile(old_key_path);
    const old_readback = try preserved_old_key.fingerprint(testing.allocator);
    defer testing.allocator.free(old_readback);
    try testing.expectEqualStrings(old_fingerprint, old_readback);
    const installed_current_key = try sign_mod.PublicKey.loadFromFile(alternate_path);
    const current_readback = try installed_current_key.fingerprint(testing.allocator);
    defer testing.allocator.free(current_readback);
    try testing.expectEqualStrings(current_fingerprint, current_readback);
}

test "official bootstrap config rejects unrelated system settings" {
    const testing = std.testing;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(path_mod.currentIo(), &root_buf);
    var ctx = Context.init(testing.allocator, root_buf[0..root_len]);
    defer ctx.deinit();
    const repo_url = "https://bootstrap.test/mere";
    const fingerprint = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    const fingerprints = [_][]const u8{fingerprint};
    const policy = testBootstrapPolicy(&fingerprints, repo_url);
    const file_path = try std.fs.path.join(testing.allocator, &.{ root_buf[0..root_len], "config.kdl" });
    defer testing.allocator.free(file_path);
    const file = try std.Io.Dir.createFileAbsolute(path_mod.currentIo(), file_path, .{});
    defer file.close(path_mod.currentIo());
    const config =
        \\settings {
        \\    init-provider "dinit"
        \\}
        \\repo "mere" {
        \\    url "https://bootstrap.test/mere"
        \\    trusted-fingerprints "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
        \\}
    ;
    try file.writeStreamingAll(path_mod.currentIo(), config);
    try testing.expectError(InitError.InvalidOfficialConfig, validateOfficialConfig(&ctx, file_path, policy));
}

test "store init refuses a dangling config symlink without treating it as missing" {
    const testing = std.testing;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(path_mod.currentIo(), &root_buf);
    const root = try std.fs.path.join(testing.allocator, &.{ root_buf[0..root_len], "root" });
    defer testing.allocator.free(root);
    try path_mod.ensureDirExists(root);

    const fingerprints = [_][]const u8{"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"};
    const policy = testBootstrapPolicy(&fingerprints, "https://bootstrap.test/mere");
    var ctx = Context.init(testing.allocator, root);
    defer ctx.deinit();
    const config_path = try config_mod.getSystemConfigPath(&ctx);
    defer ctx.allocator.free(config_path);
    try path_mod.ensureParent(config_path);
    const dangling_target = try std.fs.path.join(testing.allocator, &.{ root, "missing-config.kdl" });
    defer testing.allocator.free(dangling_target);
    try std.Io.Dir.symLinkAbsolute(path_mod.currentIo(), dangling_target, config_path, .{});

    var transfer = InitTestTransfer{
        .allocator = testing.allocator,
        .policy = policy,
        .config_bytes = "",
        .key_source_path = "",
    };
    try testing.expectError(InitError.InvalidBootstrapDestination, initializeWithClient(&ctx, .{}, transfer.client(), policy));
    try testing.expectEqual(@as(usize, 0), transfer.calls);
    try testing.expect(try entryExists(config_path));
}

test "official bootstrap key rejects malformed key-file data" {
    const testing = std.testing;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(path_mod.currentIo(), &root_buf);
    var ctx = Context.init(testing.allocator, root_buf[0..root_len]);
    defer ctx.deinit();
    const fingerprints = [_][]const u8{"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"};
    const policy = testBootstrapPolicy(&fingerprints, "https://bootstrap.test/mere");
    const file_path = try std.fs.path.join(testing.allocator, &.{ root_buf[0..root_len], "mere.pub" });
    defer testing.allocator.free(file_path);
    const file = try std.Io.Dir.createFileAbsolute(path_mod.currentIo(), file_path, .{});
    defer file.close(path_mod.currentIo());
    try file.writeStreamingAll(path_mod.currentIo(), "not a Mere public key");
    try testing.expectError(InitError.InvalidOfficialKey, validateOfficialKey(&ctx, file_path, policy));
}

test "store init refuses a symlinked key directory before touching its target" {
    const testing = std.testing;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(path_mod.currentIo(), &root_buf);
    const root = try std.fs.path.join(testing.allocator, &.{ root_buf[0..root_len], "root" });
    defer testing.allocator.free(root);
    const external_keys = try std.fs.path.join(testing.allocator, &.{ root_buf[0..root_len], "external-keys" });
    defer testing.allocator.free(external_keys);
    try path_mod.ensureDirExists(external_keys);
    const sentinel = try std.fs.path.join(testing.allocator, &.{ external_keys, "sentinel" });
    defer testing.allocator.free(sentinel);
    const sentinel_file = try std.Io.Dir.createFileAbsolute(path_mod.currentIo(), sentinel, .{});
    defer sentinel_file.close(path_mod.currentIo());
    try sentinel_file.writeStreamingAll(path_mod.currentIo(), "keep");

    const mere_dir = try std.fs.path.join(testing.allocator, &.{ root, "mere" });
    defer testing.allocator.free(mere_dir);
    try path_mod.ensureDirExists(mere_dir);
    const key_dir = try std.fs.path.join(testing.allocator, &.{ mere_dir, "keys" });
    defer testing.allocator.free(key_dir);
    try std.Io.Dir.symLinkAbsolute(path_mod.currentIo(), external_keys, key_dir, .{});

    const fingerprints = [_][]const u8{"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"};
    const policy = testBootstrapPolicy(&fingerprints, "https://bootstrap.test/mere");
    var ctx = Context.init(testing.allocator, root);
    defer ctx.deinit();
    var transfer = InitTestTransfer{
        .allocator = testing.allocator,
        .policy = policy,
        .config_bytes = "",
        .key_source_path = "",
    };
    try testing.expectError(InitError.InvalidBootstrapDestination, initializeWithClient(&ctx, .{ .no_defaults = true }, transfer.client(), policy));
    try testing.expectEqual(@as(usize, 0), transfer.calls);
    const readback = try std.Io.Dir.readFileAlloc(std.Io.Dir.cwd(), path_mod.currentIo(), sentinel, testing.allocator, .limited(8));
    defer testing.allocator.free(readback);
    try testing.expectEqualStrings("keep", readback);
}

test "store init retry repairs a visible key publication before publishing config" {
    const testing = std.testing;
    const fault_injection = @import("fault_injection.zig");
    defer fault_injection.clearForTest();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(path_mod.currentIo(), &root_buf);
    const root = try std.fs.path.join(testing.allocator, &.{ root_buf[0..root_len], "root" });
    defer testing.allocator.free(root);
    var ctx = Context.init(testing.allocator, root);
    defer ctx.deinit();
    try path_mod.ensureDirExists(root);

    var keypair = try sign_mod.generateKeyPair();
    defer keypair.secret_key.deinit();
    const fingerprint = try keypair.public_key.fingerprint(testing.allocator);
    defer testing.allocator.free(fingerprint);
    const fingerprints = [_][]const u8{fingerprint};
    const repo_url = "https://bootstrap.test/mere";
    const policy = testBootstrapPolicy(&fingerprints, repo_url);
    const config_bytes = try testBootstrapConfig(testing.allocator, repo_url, fingerprint);
    defer testing.allocator.free(config_bytes);
    const key_source_path = try std.fs.path.join(testing.allocator, &.{ root, "fixture.pub" });
    defer testing.allocator.free(key_source_path);
    try keypair.public_key.saveToFile(&ctx, key_source_path);

    var transfer = InitTestTransfer{
        .allocator = testing.allocator,
        .policy = policy,
        .config_bytes = config_bytes,
        .key_source_path = key_source_path,
    };
    const client = transfer.client();
    fault_injection.setForTest(.publish_file_after_rename, .fail);
    try testing.expectError(error.PublishedNotDurable, initializeWithClient(&ctx, .{}, client, policy));
    try errors.expectExplained(&ctx, error.PublishedNotDurable, .{});

    const key_path = try std.fs.path.join(testing.allocator, &.{ root, "mere", "keys", "mere.pub" });
    defer testing.allocator.free(key_path);
    const config_path = try config_mod.getSystemConfigPath(&ctx);
    defer ctx.allocator.free(config_path);
    try testing.expect(try entryExists(key_path));
    try testing.expect(!(try entryExists(config_path)));

    publish.failNextDirectorySyncForTest();
    try testing.expectError(error.FileSystem, initializeWithClient(&ctx, .{}, client, policy));
    try errors.expectExplained(&ctx, error.FileSystem, .{});
    try testing.expect(!(try entryExists(config_path)));

    var final = try initializeWithClient(&ctx, .{}, client, policy);
    defer final.deinit();
    try testing.expectEqual(SetupAction.installed, final.config_action);
    try testing.expect(try entryExists(config_path));
}

test "store init rerun repairs a visible but non-durable config" {
    const testing = std.testing;
    const fault_injection = @import("fault_injection.zig");
    defer fault_injection.clearForTest();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(path_mod.currentIo(), &root_buf);
    const root = try std.fs.path.join(testing.allocator, &.{ root_buf[0..root_len], "root" });
    defer testing.allocator.free(root);
    var ctx = Context.init(testing.allocator, root);
    defer ctx.deinit();
    try path_mod.ensureDirExists(root);

    var keypair = try sign_mod.generateKeyPair();
    defer keypair.secret_key.deinit();
    const fingerprint = try keypair.public_key.fingerprint(testing.allocator);
    defer testing.allocator.free(fingerprint);
    const fingerprints = [_][]const u8{fingerprint};
    const repo_url = "https://bootstrap.test/mere";
    const policy = testBootstrapPolicy(&fingerprints, repo_url);
    const config_bytes = try testBootstrapConfig(testing.allocator, repo_url, fingerprint);
    defer testing.allocator.free(config_bytes);
    const key_path = try std.fs.path.join(testing.allocator, &.{ root, "mere", "keys", "mere.pub" });
    defer testing.allocator.free(key_path);
    try path_mod.ensureParent(key_path);
    try keypair.public_key.saveToFile(&ctx, key_path);

    var transfer = InitTestTransfer{
        .allocator = testing.allocator,
        .policy = policy,
        .config_bytes = config_bytes,
        .key_source_path = "",
    };
    const client = transfer.client();
    fault_injection.setForTest(.publish_file_after_rename, .fail);
    try testing.expectError(error.PublishedNotDurable, initializeWithClient(&ctx, .{}, client, policy));
    try errors.expectExplained(&ctx, error.PublishedNotDurable, .{});

    const config_path = try config_mod.getSystemConfigPath(&ctx);
    defer ctx.allocator.free(config_path);
    try testing.expect(try entryExists(config_path));
    try testing.expectEqual(@as(usize, 1), transfer.calls);

    publish.failNextDirectorySyncForTest();
    try testing.expectError(error.FileSystem, initializeWithClient(&ctx, .{}, client, policy));
    try errors.expectExplained(&ctx, error.FileSystem, .{});
    try testing.expectEqual(@as(usize, 1), transfer.calls);

    var repaired = try initializeWithClient(&ctx, .{}, client, policy);
    defer repaired.deinit();
    try testing.expectEqual(SetupAction.already_present, repaired.config_action);
    try testing.expectEqual(@as(usize, 1), transfer.calls);
}
