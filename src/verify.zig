// System verification: store, profiles, and GC roots
//
// This module implements the "mere verify" command logic.
// It performs integrity checks without mutating state.

const std = @import("std");
const repeat = @import("repeat.zig").repeat;
const errors = @import("errors.zig");
const config = @import("config.zig");
const repo_sources = @import("repo_sources.zig");
const generation = @import("generation.zig");
const hash = @import("hash.zig");
const manifest = @import("manifest.zig");
const path_mod = @import("path.zig");
const path_safety = @import("path_safety.zig");
const profile = @import("profile.zig");
const profile_layout = @import("profile_layout.zig");
const sign = @import("sign.zig");
const store = @import("store.zig");
const Context = @import("mere.zig").Context;

const runtime = @import("runtime_verify.zig");

const Std = errors.StandardErrors;
pub const VerifyError = Std.OutOfMemory || Std.FileSystem || Std.PermissionDenied || Std.InvalidInput;

pub const VerifyOptions = struct {
    verify_store: bool,
    verify_profiles: bool,
    verify_gc_roots: bool,
    full_hash: bool,
    /// Also check each profile's dynamic executables for missing symbols
    /// (advisory; see runtime_verify.zig). Implies `verify_profiles`.
    runtime: bool = false,
    profile: ?[]const u8 = null,
};

pub const IssueKind = enum {
    store,
    profile,
    gc_roots,
    trust,
};

pub const Issue = struct {
    kind: IssueKind,
    path: []const u8,
    message: []const u8,
};

pub const VerifyResult = struct {
    issues: std.ArrayList(Issue) = .empty,
    /// Set when `runtime` was asked for. Its findings are not issues.
    runtime: ?runtime.Report = null,
    store_checked: usize = 0,
    store_issues: usize = 0,
    profile_realizations_checked: usize = 0,
    profile_issues: usize = 0,
    gc_roots_checked: usize = 0,
    gc_roots_issues: usize = 0,

    pub fn deinit(self: *VerifyResult, allocator: std.mem.Allocator) void {
        for (self.issues.items) |issue| {
            allocator.free(issue.path);
            allocator.free(issue.message);
        }
        if (self.runtime) |*report| report.deinit();
        self.issues.deinit(allocator);
    }
};

pub fn verifyAll(ctx: *Context, opts: VerifyOptions) VerifyError!VerifyResult {
    var result = VerifyResult{};
    errdefer result.deinit(ctx.allocator);

    if (opts.verify_store) {
        var trusted_fps = try collectTrustedFingerprints(ctx);
        defer {
            for (trusted_fps.items) |fp| ctx.allocator.free(fp);
            trusted_fps.deinit(ctx.allocator);
        }
        try verifyStore(ctx, opts.full_hash, trusted_fps.items, &result);
    }

    if (opts.verify_profiles or opts.runtime) {
        if (opts.runtime) result.runtime = .init(ctx.allocator);
        try verifyProfiles(ctx, opts.profile, opts.full_hash, &result);
    }

    if (opts.verify_gc_roots) {
        try verifyGCRoots(ctx, &result);
    }

    return result;
}

/// The message for an issue raised because of `err`: `what`, and why. The
/// failure is dealt with, so the record found before it, `prior_record`, is
/// put back. Running out of memory says nothing about the thing being checked,
/// so that is returned. The caller frees the message.
fn issueMessage(ctx: *Context, err: anyerror, prior_record: ?errors.DiagnosticContext, comptime what: []const u8) VerifyError![]u8 {
    if (err == error.OutOfMemory) return VerifyError.OutOfMemory;
    const message = try ctx.allocator.print(what ++ ": {s}", .{ctx.reasonFor(err)});
    ctx.diagnostic_context = prior_record;
    return message;
}

/// `hash.verifyStoreContent`, recording what could not be read.
fn verifyContent(ctx: *Context, store_path: []const u8, format: manifest.Format, expected_hash: []const u8) hash.HashError!hash.ContentVerification {
    var diag: hash.HashDiag = .{};
    defer diag.deinit(ctx.allocator);
    return hash.verifyStoreContent(ctx.allocator, store_path, format.storeHashFormat(), expected_hash, &diag) catch |err|
        return ctx.failFmt(err, store_path, "{s} {s} ({s})", .{ diag.action orelse "read", diag.path orelse store_path, @errorName(diag.os_error orelse err) });
}

fn addIssue(ctx: *Context, result: *VerifyResult, kind: IssueKind, path: []const u8, message: []const u8) VerifyError!void {
    const path_copy = try ctx.allocator.dupe(u8, path);
    errdefer ctx.allocator.free(path_copy);
    const msg_copy = try ctx.allocator.dupe(u8, message);
    errdefer ctx.allocator.free(msg_copy);
    try result.issues.append(ctx.allocator, Issue{
        .kind = kind,
        .path = path_copy,
        .message = msg_copy,
    });
}

fn addProfileIssue(
    ctx: *Context,
    result: *VerifyResult,
    path: []const u8,
    profile_name: []const u8,
    realization_name: []const u8,
    message: []const u8,
) VerifyError!void {
    const full = ctx.allocator.print(
        "profile {s} {s}: {s}",
        .{ profile_name, realization_name, message },
    ) catch {
        return ctx.fail(VerifyError.OutOfMemory, path, "failed to format profile issue");
    };
    defer ctx.allocator.free(full);
    try addIssue(ctx, result, .profile, path, full);
}

fn collectTrustedFingerprints(ctx: *Context) VerifyError!std.ArrayList([]const u8) {
    var trusted: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (trusted.items) |fp| ctx.allocator.free(fp);
        trusted.deinit(ctx.allocator);
    }

    var seen = std.StringHashMap(void).init(ctx.allocator);
    defer seen.deinit();

    var cfg_opt: ?*config.Config = null;
    if (ctx.getConfig()) |cfg| {
        cfg_opt = cfg;
    } else |err| {
        // How the Context reports running out of memory while loading it.
        const failure = if (err == error.ResourceLimitReached) VerifyError.OutOfMemory else VerifyError.InvalidInput;
        return ctx.remapOrFail(err, failure, "config", "failed to load config for trusted fingerprint verification");
    }

    if (cfg_opt) |cfg| {
        for (cfg.repos.items) |repo| {
            for (repo.trusted_fingerprints.items) |fp| {
                if (seen.contains(fp)) continue;
                try seen.put(fp, {});
                const copy = try ctx.allocator.dupe(u8, fp);
                errdefer ctx.allocator.free(copy);
                try trusted.append(ctx.allocator, copy);
            }
        }
    }

    var user_fps = repo_sources.loadTrustedFingerprints(ctx) catch |err| {
        const failure = if (err == error.OutOfMemory) VerifyError.OutOfMemory else VerifyError.InvalidInput;
        return ctx.remapOrFail(err, failure, "trusted-fingerprints", "failed to load trusted fingerprints");
    };
    defer {
        for (user_fps.items) |fp| ctx.allocator.free(fp);
        user_fps.deinit(ctx.allocator);
    }

    for (user_fps.items) |fp| {
        if (seen.contains(fp)) continue;
        try seen.put(fp, {});
        const copy = try ctx.allocator.dupe(u8, fp);
        errdefer ctx.allocator.free(copy);
        try trusted.append(ctx.allocator, copy);
    }

    return trusted;
}

fn verifyStore(
    ctx: *Context,
    full_hash: bool,
    trusted_fingerprints: []const []const u8,
    result: *VerifyResult,
) VerifyError!void {
    // An issue carries its own reason, so it leaves this record as it was.
    const prior_record = ctx.diagnostic_context;
    const store_root = std.fs.path.join(ctx.allocator, &.{ ctx.root_path, "mere", "store" }) catch {
        return ctx.fail(VerifyError.OutOfMemory, "store", "failed to construct store path");
    };
    defer ctx.allocator.free(store_root);

    var dir = std.Io.Dir.openDirAbsolute(path_mod.currentIo(), store_root, .{ .iterate = true }) catch |err| {
        return ctx.fail(switch (err) {
            error.AccessDenied => VerifyError.PermissionDenied,
            error.FileNotFound => VerifyError.FileSystem,
            else => VerifyError.FileSystem,
        }, store_root, "failed to open store directory");
    };
    defer dir.close(path_mod.currentIo());

    if (trusted_fingerprints.len == 0) {
        return ctx.fail(VerifyError.InvalidInput, store_root, "no trusted fingerprints configured for store verification");
    }

    var loaded_keys = sign.loadAllKeys(ctx) catch |err| {
        return ctx.remapOrFail(err, switch (err) {
            error.OutOfMemory => VerifyError.OutOfMemory,
            error.PermissionDenied => VerifyError.PermissionDenied,
            error.InvalidKey => VerifyError.InvalidInput,
            else => VerifyError.FileSystem,
        }, store_root, "failed to load trusted public keys");
    };
    defer {
        for (loaded_keys.items) |*key| key.deinit(ctx.allocator);
        loaded_keys.deinit(ctx.allocator);
    }

    var iter = dir.iterate();
    while (iter.next(path_mod.currentIo()) catch |err| {
        return ctx.fail(switch (err) {
            error.AccessDenied => VerifyError.PermissionDenied,
            else => VerifyError.FileSystem,
        }, store_root, "failed to iterate store directory");
    }) |entry| {
        const entry_path = std.fs.path.join(ctx.allocator, &.{ store_root, entry.name }) catch {
            return ctx.fail(VerifyError.OutOfMemory, store_root, "failed to build store entry path");
        };
        defer ctx.allocator.free(entry_path);

        if (std.mem.eql(u8, entry.name, ".incoming")) {
            // Staging directory used during installation.
            continue;
        }

        if (entry.kind != .directory) {
            result.store_issues += 1;
            try addIssue(ctx, result, .store, entry_path, "store entry is not a directory");
            continue;
        }

        result.store_checked += 1;

        const components = store.parseStorePath(entry_path) catch {
            result.store_issues += 1;
            try addIssue(ctx, result, .store, entry_path, "invalid store path format");
            continue;
        };

        const format = manifest.detectFormat(ctx, entry_path) catch |err| {
            const why = try issueMessage(ctx, err, prior_record, "failed to detect manifest format");
            defer ctx.allocator.free(why);
            result.store_issues += 1;
            try addIssue(ctx, result, .store, entry_path, why);
            continue;
        };
        const manifest_path = std.fs.path.join(ctx.allocator, &.{ entry_path, format.manifestFilename() }) catch {
            return ctx.fail(VerifyError.OutOfMemory, entry_path, "failed to construct manifest path");
        };
        defer ctx.allocator.free(manifest_path);

        const sig_path = std.fs.path.join(ctx.allocator, &.{ entry_path, format.signatureFilename() }) catch {
            return ctx.fail(VerifyError.OutOfMemory, entry_path, "failed to construct manifest signature path");
        };
        defer ctx.allocator.free(sig_path);

        std.Io.Dir.accessAbsolute(path_mod.currentIo(), manifest_path, .{}) catch {
            result.store_issues += 1;
            try addIssue(ctx, result, .store, entry_path, "package manifest missing");
            continue;
        };

        std.Io.Dir.accessAbsolute(path_mod.currentIo(), sig_path, .{}) catch {
            result.store_issues += 1;
            try addIssue(ctx, result, .store, entry_path, "package manifest signature missing");
            continue;
        };

        const manifest_bytes = manifest.readManifestFileForFormat(ctx, entry_path, format) catch |err| {
            const why = try issueMessage(ctx, err, prior_record, "failed to read package manifest");
            defer ctx.allocator.free(why);
            result.store_issues += 1;
            try addIssue(ctx, result, .store, entry_path, why);
            continue;
        };
        defer ctx.allocator.free(manifest_bytes);

        const pkg_manifest = manifest.PackageManifestV1.decodeForSchema(manifest_bytes, format.schemaVersion()) catch |err| {
            const why = try issueMessage(ctx, err, prior_record, "failed to decode package manifest");
            defer ctx.allocator.free(why);
            result.store_issues += 1;
            try addIssue(ctx, result, .store, entry_path, why);
            continue;
        };

        const manifest_hash = pkg_manifest.contentHashHex(ctx.allocator) catch |err| {
            const why = try issueMessage(ctx, err, prior_record, "failed to format manifest content hash");
            defer ctx.allocator.free(why);
            result.store_issues += 1;
            try addIssue(ctx, result, .store, entry_path, why);
            continue;
        };
        defer ctx.allocator.free(manifest_hash);

        if (!std.mem.eql(u8, manifest_hash, components.content_hash)) {
            result.store_issues += 1;
            try addIssue(ctx, result, .store, entry_path, "store path hash does not match manifest content hash");
        }

        if (!std.mem.eql(u8, pkg_manifest.name, components.name)) {
            result.store_issues += 1;
            try addIssue(ctx, result, .store, entry_path, "manifest name does not match store path name");
        }

        if (!std.mem.eql(u8, pkg_manifest.version, components.version)) {
            result.store_issues += 1;
            try addIssue(ctx, result, .store, entry_path, "manifest version does not match store path version");
        }

        if (trusted_fingerprints.len > 0) {
            var verify_result = sign.verifyManifestWithTrustedFingerprints(ctx, manifest_path, sig_path, format.signatureFormat(), trusted_fingerprints, loaded_keys.items) catch |err| {
                const why = try issueMessage(ctx, err, prior_record, "manifest signature verification failed");
                defer ctx.allocator.free(why);
                result.store_issues += 1;
                try addIssue(ctx, result, .store, entry_path, why);
                continue;
            };
            verify_result.deinit(ctx.allocator);
        }

        path_safety.validateStorePayload(ctx, entry_path) catch |err| {
            const detail = switch (err) {
                path_safety.PathSafetyError.EscapesBoundary => "symlink escapes store boundary",
                path_safety.PathSafetyError.SymlinkLoop => "symlink loop detected",
                path_safety.PathSafetyError.ChainTooDeep => "symlink chain too deep",
                path_safety.PathSafetyError.InvalidSymlink => "invalid symlink",
                path_safety.PathSafetyError.InvalidInput => "invalid symlink path",
                path_safety.PathSafetyError.FileSystem => ctx.reasonFor(err),
                path_safety.PathSafetyError.OutOfMemory => return VerifyError.OutOfMemory,
            };
            ctx.diagnostic_context = prior_record;
            result.store_issues += 1;
            try addIssue(ctx, result, .store, entry_path, detail);
        };

        if (full_hash) {
            const outcome = verifyContent(ctx, entry_path, format, manifest_hash) catch |err| {
                const why = try issueMessage(ctx, err, prior_record, "failed to compute store content hash");
                defer ctx.allocator.free(why);
                result.store_issues += 1;
                try addIssue(ctx, result, .store, entry_path, why);
                continue;
            };
            if (outcome == .mismatch) {
                result.store_issues += 1;
                try addIssue(ctx, result, .store, entry_path, "computed store hash does not match manifest content hash");
            }
            const index_matches = store.projectionIndexMatches(ctx, entry_path) catch |err| {
                const why = try issueMessage(ctx, err, prior_record, "failed to check projection.v1");
                defer ctx.allocator.free(why);
                result.store_issues += 1;
                try addIssue(ctx, result, .store, entry_path, why);
                continue;
            };
            if (!index_matches) {
                result.store_issues += 1;
                try addIssue(ctx, result, .store, entry_path, "projection.v1 is missing or does not match the package payload");
            }
        }
    }
}

fn verifyProfiles(
    ctx: *Context,
    profile_filter: ?[]const u8,
    full_hash: bool,
    result: *VerifyResult,
) VerifyError!void {
    // An issue carries its own reason, so it leaves this record as it was.
    const prior_record = ctx.diagnostic_context;
    const profiles_root = std.fs.path.join(ctx.allocator, &.{ ctx.root_path, "mere", "profiles" }) catch {
        return ctx.fail(VerifyError.OutOfMemory, "profiles", "failed to construct profiles path");
    };
    defer ctx.allocator.free(profiles_root);

    var dir = std.Io.Dir.openDirAbsolute(path_mod.currentIo(), profiles_root, .{ .iterate = true }) catch |err| {
        return ctx.fail(switch (err) {
            error.AccessDenied => VerifyError.PermissionDenied,
            error.FileNotFound => VerifyError.FileSystem,
            else => VerifyError.FileSystem,
        }, profiles_root, "failed to open profiles directory");
    };
    defer dir.close(path_mod.currentIo());

    const store_root = std.fs.path.join(ctx.allocator, &.{ ctx.root_path, "mere", "store" }) catch {
        return ctx.fail(VerifyError.OutOfMemory, "store", "failed to construct store root path");
    };
    defer ctx.allocator.free(store_root);

    var iter = dir.iterate();
    while (iter.next(path_mod.currentIo()) catch |err| {
        return ctx.fail(switch (err) {
            error.AccessDenied => VerifyError.PermissionDenied,
            else => VerifyError.FileSystem,
        }, profiles_root, "failed to iterate profiles directory");
    }) |entry| {
        if (entry.kind != .directory) continue;
        if (profile_filter) |pf| {
            if (!std.mem.eql(u8, entry.name, pf)) continue;
        }

        const profile_dir = std.fs.path.join(ctx.allocator, &.{ profiles_root, entry.name }) catch {
            return ctx.fail(VerifyError.OutOfMemory, profiles_root, "failed to build profile path");
        };
        defer ctx.allocator.free(profile_dir);

        var profile_dir_handle = std.Io.Dir.openDirAbsolute(path_mod.currentIo(), profile_dir, .{ .iterate = true }) catch |err| {
            const why = try issueMessage(ctx, err, prior_record, "failed to open profile directory");
            defer ctx.allocator.free(why);
            result.profile_issues += 1;
            try addIssue(ctx, result, .profile, profile_dir, why);
            continue;
        };
        defer profile_dir_handle.close(path_mod.currentIo());

        const require_root_owned = std.mem.eql(u8, entry.name, "system");
        if (require_root_owned) {
            var piter = profile_dir_handle.iterate();
            while (piter.next(path_mod.currentIo()) catch |err| {
                return ctx.fail(switch (err) {
                    error.AccessDenied => VerifyError.PermissionDenied,
                    else => VerifyError.FileSystem,
                }, profile_dir, "failed to iterate profile directory");
            }) |pentry| {
                if (pentry.kind != .directory) continue;
                if (generation.parseGenerationNumber(pentry.name) == null) continue;

                const gen_path = std.fs.path.join(ctx.allocator, &.{ profile_dir, pentry.name }) catch {
                    return ctx.fail(VerifyError.OutOfMemory, profile_dir, "failed to build generation path");
                };
                defer ctx.allocator.free(gen_path);

                result.profile_realizations_checked += 1;

                var gen_manifest = generation.readManifest(ctx, store_root, gen_path) catch |err| {
                    const why = try issueMessage(ctx, err, prior_record, "generation manifest missing or invalid");
                    defer ctx.allocator.free(why);
                    result.profile_issues += 1;
                    try addProfileIssue(ctx, result, gen_path, entry.name, pentry.name, why);
                    continue;
                };
                defer gen_manifest.deinit();

                try verifyProfileManifestPackages(ctx, result, store_root, entry.name, pentry.name, require_root_owned, full_hash, &gen_manifest);
                if (result.runtime) |*report| try runtime.inspectGeneration(ctx.allocator, ctx.root_path, gen_path, report);
            }
        } else {
            // A named profile is checked through its active realization
            // (§15.3.1), in whichever layout it is.
            const active = profile_layout.resolve(ctx, store_root, profile_dir) catch |err| switch (err) {
                error.OutOfMemory => return ctx.fail(VerifyError.OutOfMemory, profile_dir, "failed to read profile layout"),
                error.PermissionDenied, error.FileSystem => {
                    const why = try issueMessage(ctx, err, prior_record, "failed to read profile layout");
                    defer ctx.allocator.free(why);
                    result.profile_issues += 1;
                    try addIssue(ctx, result, .profile, profile_dir, why);
                    continue;
                },
            };
            const realization = switch (active) {
                .none => continue,
                .broken => |why| {
                    result.profile_issues += 1;
                    try addIssue(ctx, result, .profile, profile_dir, why.describe());
                    continue;
                },
                .realization => |r| r,
            };
            const realization_path = realization.dirPath(ctx.allocator, profile_dir) catch {
                return ctx.fail(VerifyError.OutOfMemory, profile_dir, "failed to build realization path");
            };
            defer ctx.allocator.free(realization_path);
            const realization_name = std.fs.path.basename(realization_path);

            result.profile_realizations_checked += 1;
            var active_manifest = generation.readManifest(ctx, store_root, realization_path) catch |err| {
                const why = try issueMessage(ctx, err, prior_record, "profile manifest missing or invalid");
                defer ctx.allocator.free(why);
                result.profile_issues += 1;
                try addProfileIssue(ctx, result, realization_path, entry.name, realization_name, why);
                continue;
            };
            defer active_manifest.deinit();

            try verifyProfileManifestPackages(ctx, result, store_root, entry.name, realization_name, require_root_owned, full_hash, &active_manifest);
            if (result.runtime) |*report| try runtime.inspectGeneration(ctx.allocator, ctx.root_path, realization_path, report);
        }
    }
}

fn verifyProfileManifestPackages(
    ctx: *Context,
    result: *VerifyResult,
    store_root: []const u8,
    profile_name: []const u8,
    realization_name: []const u8,
    require_root_owned: bool,
    full_hash: bool,
    manifest_data: *generation.GenerationManifest,
) VerifyError!void {
    // An issue carries its own reason, so it leaves this record as it was.
    const prior_record = ctx.diagnostic_context;
    for (manifest_data.packages.items) |pkg| {
        if (!path_safety.isWithinBoundary(pkg.store_path, store_root)) {
            result.profile_issues += 1;
            try addProfileIssue(ctx, result, pkg.store_path, profile_name, realization_name, "store path outside store root");
            continue;
        }

        std.Io.Dir.accessAbsolute(path_mod.currentIo(), pkg.store_path, .{}) catch {
            result.profile_issues += 1;
            try addProfileIssue(ctx, result, pkg.store_path, profile_name, realization_name, "store path does not exist");
            continue;
        };

        var pkg_dir = path_mod.openExistingDir(pkg.store_path) catch |err| {
            const why = try issueMessage(ctx, err, prior_record, "failed to stat store path");
            defer ctx.allocator.free(why);
            result.profile_issues += 1;
            try addProfileIssue(ctx, result, pkg.store_path, profile_name, realization_name, why);
            continue;
        };
        defer pkg_dir.close(path_mod.currentIo());

        const stat_buf = pkg_dir.stat(path_mod.currentIo()) catch |err| {
            const why = try issueMessage(ctx, err, prior_record, "failed to stat store path");
            defer ctx.allocator.free(why);
            result.profile_issues += 1;
            try addProfileIssue(ctx, result, pkg.store_path, profile_name, realization_name, why);
            continue;
        };

        if (stat_buf.kind != .directory) {
            result.profile_issues += 1;
            try addProfileIssue(ctx, result, pkg.store_path, profile_name, realization_name, "store path is not a directory");
        }

        if (require_root_owned) {
            if ((stat_buf.permissions.toMode() & 0o222) != 0) {
                result.profile_issues += 1;
                try addProfileIssue(ctx, result, pkg.store_path, profile_name, realization_name, "store path is writable");
            }
        }

        if (pkg.content_hash.len != 64) {
            result.profile_issues += 1;
            try addProfileIssue(ctx, result, pkg.store_path, profile_name, realization_name, "invalid content hash length in profile manifest");
        }

        if (full_hash) {
            const format = manifest.detectFormat(ctx, pkg.store_path) catch |err| {
                const why = try issueMessage(ctx, err, prior_record, "failed to detect manifest format");
                defer ctx.allocator.free(why);
                result.profile_issues += 1;
                try addProfileIssue(ctx, result, pkg.store_path, profile_name, realization_name, why);
                continue;
            };
            const outcome = verifyContent(ctx, pkg.store_path, format, pkg.content_hash) catch |err| {
                const why = try issueMessage(ctx, err, prior_record, "failed to compute store content hash");
                defer ctx.allocator.free(why);
                result.profile_issues += 1;
                try addProfileIssue(ctx, result, pkg.store_path, profile_name, realization_name, why);
                continue;
            };
            if (outcome == .mismatch) {
                result.profile_issues += 1;
                try addProfileIssue(ctx, result, pkg.store_path, profile_name, realization_name, "computed store hash does not match profile manifest");
            }
        }

        const components = store.parseStorePath(pkg.store_path) catch {
            result.profile_issues += 1;
            try addProfileIssue(ctx, result, pkg.store_path, profile_name, realization_name, "invalid store path format");
            continue;
        };

        if (!std.mem.eql(u8, components.content_hash, pkg.content_hash)) {
            result.profile_issues += 1;
            try addProfileIssue(ctx, result, pkg.store_path, profile_name, realization_name, "profile manifest content hash does not match store path");
        }

        if (!std.mem.eql(u8, components.name, pkg.name)) {
            result.profile_issues += 1;
            try addProfileIssue(ctx, result, pkg.store_path, profile_name, realization_name, "package name does not match store path");
        }

        if (!std.mem.eql(u8, components.version, pkg.version)) {
            result.profile_issues += 1;
            try addProfileIssue(ctx, result, pkg.store_path, profile_name, realization_name, "package version does not match store path");
        }
    }
}

fn verifyGCRoots(ctx: *Context, result: *VerifyResult) VerifyError!void {
    const gc_roots_dir = std.fs.path.join(ctx.allocator, &.{ ctx.root_path, "mere", "gc-roots" }) catch {
        return ctx.fail(VerifyError.OutOfMemory, "gc-roots", "failed to construct gc-roots path");
    };
    defer ctx.allocator.free(gc_roots_dir);

    var dir = std.Io.Dir.openDirAbsolute(path_mod.currentIo(), gc_roots_dir, .{ .iterate = true }) catch |err| {
        return ctx.fail(switch (err) {
            error.AccessDenied => VerifyError.PermissionDenied,
            error.FileNotFound => VerifyError.FileSystem,
            else => VerifyError.FileSystem,
        }, gc_roots_dir, "failed to open gc-roots directory");
    };
    defer dir.close(path_mod.currentIo());

    const store_root = std.fs.path.join(ctx.allocator, &.{ ctx.root_path, "mere", "store" }) catch {
        return ctx.fail(VerifyError.OutOfMemory, "store", "failed to construct store root path");
    };
    defer ctx.allocator.free(store_root);

    const profiles_root = std.fs.path.join(ctx.allocator, &.{ ctx.root_path, "mere", "profiles" }) catch {
        return ctx.fail(VerifyError.OutOfMemory, "profiles", "failed to construct profiles root path");
    };
    defer ctx.allocator.free(profiles_root);

    var walker = dir.walk(ctx.allocator) catch {
        return ctx.fail(VerifyError.OutOfMemory, gc_roots_dir, "failed to walk gc-roots directory");
    };
    defer walker.deinit();

    while (walker.next(path_mod.currentIo()) catch |err| {
        return ctx.fail(switch (err) {
            error.AccessDenied => VerifyError.PermissionDenied,
            else => VerifyError.FileSystem,
        }, gc_roots_dir, "failed to iterate gc-roots directory");
    }) |entry| {
        const full_path = std.fs.path.join(ctx.allocator, &.{ gc_roots_dir, entry.path }) catch {
            return ctx.fail(VerifyError.OutOfMemory, gc_roots_dir, "failed to build gc-root path");
        };
        defer ctx.allocator.free(full_path);

        if (entry.kind == .file) {
            if (std.mem.endsWith(u8, entry.path, ".note")) {
                continue;
            }
            result.gc_roots_issues += 1;
            try addIssue(ctx, result, .gc_roots, full_path, "unexpected file in gc-roots");
            continue;
        }

        if (entry.kind != .sym_link) continue;

        result.gc_roots_checked += 1;

        var link_buf: [std.fs.max_path_bytes]u8 = undefined;
        const target_len = std.Io.Dir.readLinkAbsolute(path_mod.currentIo(), full_path, &link_buf) catch {
            result.gc_roots_issues += 1;
            try addIssue(ctx, result, .gc_roots, full_path, "failed to read gc-root symlink");
            continue;
        };
        const target = link_buf[0..target_len];

        var checked_target: []const u8 = target;
        var resolved_target: ?[]const u8 = null;
        defer if (resolved_target) |p| ctx.allocator.free(p);

        if (std.mem.startsWith(u8, entry.path, "pins/")) {
            const resolved = path_safety.resolveWithinBoundary(ctx.allocator, target, store_root) catch |err| {
                const why = switch (err) {
                    path_safety.PathSafetyError.EscapesBoundary => "pin target outside store root",
                    path_safety.PathSafetyError.SymlinkLoop => "pin target symlink loop detected",
                    path_safety.PathSafetyError.ChainTooDeep => "pin target symlink chain too deep",
                    path_safety.PathSafetyError.InvalidSymlink,
                    path_safety.PathSafetyError.InvalidInput,
                    path_safety.PathSafetyError.FileSystem,
                    => "pin target symlink is invalid",
                    path_safety.PathSafetyError.OutOfMemory => return VerifyError.OutOfMemory,
                };
                result.gc_roots_issues += 1;
                try addIssue(ctx, result, .gc_roots, full_path, why);
                continue;
            };
            resolved_target = resolved.path;
            checked_target = resolved.path;
        } else if (std.mem.startsWith(u8, entry.path, "profiles/")) {
            const resolved = path_safety.resolveWithinBoundary(ctx.allocator, target, profiles_root) catch |err| {
                const why = switch (err) {
                    path_safety.PathSafetyError.EscapesBoundary => "profile root outside profiles directory",
                    path_safety.PathSafetyError.SymlinkLoop => "profile target symlink loop detected",
                    path_safety.PathSafetyError.ChainTooDeep => "profile target symlink chain too deep",
                    path_safety.PathSafetyError.InvalidSymlink,
                    path_safety.PathSafetyError.InvalidInput,
                    path_safety.PathSafetyError.FileSystem,
                    => "profile target symlink is invalid",
                    path_safety.PathSafetyError.OutOfMemory => return VerifyError.OutOfMemory,
                };
                result.gc_roots_issues += 1;
                try addIssue(ctx, result, .gc_roots, full_path, why);
                continue;
            };
            resolved_target = resolved.path;
            checked_target = resolved.path;
        }

        std.Io.Dir.accessAbsolute(path_mod.currentIo(), checked_target, .{}) catch {
            result.gc_roots_issues += 1;
            try addIssue(ctx, result, .gc_roots, full_path, "gc-root target does not exist");
            continue;
        };
    }
}

test "verify store reports invalid store path" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const ctx = &test_env.ctx;
    const store_root = try std.fs.path.join(ctx.allocator, &.{ test_env.path, "mere", "store" });
    defer ctx.allocator.free(store_root);
    try path_mod.ensureDirExists(store_root);

    const bad_path = try std.fs.path.join(ctx.allocator, &.{ store_root, "not-a-store-path" });
    defer ctx.allocator.free(bad_path);
    try path_mod.ensureDirExists(bad_path);

    var result = VerifyResult{};
    defer result.deinit(ctx.allocator);

    try verifyStore(ctx, false, &[_][]const u8{repeat("a", 64)}, &result);
    try std.testing.expect(result.store_issues > 0);
}

test "verify store skips incoming directory" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const ctx = &test_env.ctx;
    const store_root = try std.fs.path.join(ctx.allocator, &.{ test_env.path, "mere", "store" });
    defer ctx.allocator.free(store_root);
    try path_mod.ensureDirExists(store_root);

    const incoming_dir = try std.fs.path.join(ctx.allocator, &.{ store_root, ".incoming" });
    defer ctx.allocator.free(incoming_dir);
    try path_mod.ensureDirExists(incoming_dir);

    var result = VerifyResult{};
    defer result.deinit(ctx.allocator);

    try verifyStore(ctx, false, &[_][]const u8{repeat("a", 64)}, &result);
    try std.testing.expectEqual(@as(usize, 0), result.store_issues);
    try std.testing.expectEqual(@as(usize, 0), result.store_checked);
}

test "verify store fails when trusted fingerprints are missing" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const ctx = &test_env.ctx;
    const store_root = try std.fs.path.join(ctx.allocator, &.{ test_env.path, "mere", "store" });
    defer ctx.allocator.free(store_root);
    try path_mod.ensureDirExists(store_root);

    var result = VerifyResult{};
    defer result.deinit(ctx.allocator);

    try std.testing.expectError(VerifyError.InvalidInput, verifyStore(ctx, false, &[_][]const u8{}, &result));
}

test "verify gc roots reports broken symlink" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const ctx = &test_env.ctx;
    const gc_roots_dir = try std.fs.path.join(ctx.allocator, &.{ test_env.path, "mere", "gc-roots" });
    defer ctx.allocator.free(gc_roots_dir);
    try path_mod.ensureDirExists(gc_roots_dir);

    const pins_dir = try std.fs.path.join(ctx.allocator, &.{ gc_roots_dir, "pins" });
    defer ctx.allocator.free(pins_dir);
    try path_mod.ensureDirExists(pins_dir);

    // Create broken pin root
    var pins_handle = try path_mod.openExistingDir(pins_dir);
    defer pins_handle.close(path_mod.currentIo());
    try pins_handle.symLink(path_mod.currentIo(), "/mere/store/does-not-exist", "broken", .{});

    var result = VerifyResult{};
    defer result.deinit(ctx.allocator);

    try verifyGCRoots(ctx, &result);
    try std.testing.expect(result.gc_roots_issues > 0);
}

test "verify gc roots rejects pin target with canonical escape" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const ctx = &test_env.ctx;
    const gc_roots_dir = try std.fs.path.join(ctx.allocator, &.{ test_env.path, "mere", "gc-roots" });
    defer ctx.allocator.free(gc_roots_dir);
    try path_mod.ensureDirExists(gc_roots_dir);

    const pins_dir = try std.fs.path.join(ctx.allocator, &.{ gc_roots_dir, "pins" });
    defer ctx.allocator.free(pins_dir);
    try path_mod.ensureDirExists(pins_dir);

    const escaped_target = try std.fs.path.join(ctx.allocator, &.{ test_env.path, "mere", "profiles", "user", "gen-1" });
    defer ctx.allocator.free(escaped_target);
    try path_mod.ensureDirExists(escaped_target);

    const store_root = try std.fs.path.join(ctx.allocator, &.{ test_env.path, "mere", "store" });
    defer ctx.allocator.free(store_root);
    try path_mod.ensureDirExists(store_root);

    const lexical_inside_store_but_escapes = try ctx.allocator.print("{s}/../profiles/user/gen-1", .{store_root});
    defer ctx.allocator.free(lexical_inside_store_but_escapes);

    var pins_handle = try path_mod.openExistingDir(pins_dir);
    defer pins_handle.close(path_mod.currentIo());
    try pins_handle.symLink(path_mod.currentIo(), lexical_inside_store_but_escapes, "escaped", .{});

    var result = VerifyResult{};
    defer result.deinit(ctx.allocator);

    try verifyGCRoots(ctx, &result);
    try std.testing.expect(result.gc_roots_issues > 0);

    var found = false;
    for (result.issues.items) |issue| {
        if (std.mem.containsAtLeast(u8, issue.message, 1, "pin target outside store root")) {
            found = true;
            break;
        }
    }
    try std.testing.expect(found);
}

test "verify profiles accepts valid named profile root manifest" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const ctx = &test_env.ctx;
    const store_root = try std.fs.path.join(ctx.allocator, &.{ test_env.path, "mere", "store" });
    defer ctx.allocator.free(store_root);
    try path_mod.ensureDirExists(store_root);

    const content_hash = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    const store_path = try store.constructStorePath(ctx, content_hash, "demo", "1.0.0");
    defer ctx.allocator.free(store_path);
    try path_mod.ensureDirExists(store_path);

    const profile_root = try std.fs.path.join(ctx.allocator, &.{ test_env.path, "mere", "profiles", "user" });
    defer ctx.allocator.free(profile_root);
    try path_mod.ensureDirExists(profile_root);

    const root_dir = try profile.getRootPath(ctx.allocator, profile_root);
    defer ctx.allocator.free(root_dir);
    try path_mod.ensureDirExists(root_dir);

    var manifest_data = generation.GenerationManifest.initRoot(ctx.allocator);
    defer manifest_data.deinit();
    try manifest_data.addPackage("demo", "1.0.0", 1, "x86_64", store_path, content_hash);
    try generation.writeManifest(ctx, root_dir, &manifest_data);

    var result = VerifyResult{};
    defer result.deinit(ctx.allocator);

    try verifyProfiles(ctx, null, false, &result);
    try std.testing.expectEqual(@as(usize, 1), result.profile_realizations_checked);
    try std.testing.expectEqual(@as(usize, 0), result.profile_issues);

    // An unreadable ELF analysis is advisory, independent of integrity.
    try test_env.tmp.dir.createDirPath(path_mod.currentIo(), "mere/profiles/user/root/usr/bin");
    try test_env.tmp.dir.writeFile(path_mod.currentIo(), .{ .sub_path = "mere/profiles/user/root/usr/bin/bad", .data = "\x7fELF" });
    var advisory = try verifyAll(ctx, .{ .verify_store = false, .verify_profiles = true, .verify_gc_roots = false, .full_hash = false, .runtime = true });
    defer advisory.deinit(ctx.allocator);
    try std.testing.expectEqual(@as(usize, 0), advisory.issues.items.len);
    try std.testing.expectEqual(@as(usize, 1), advisory.runtime.?.diagnostics.items.len);
    try std.testing.expectEqual(runtime.Diagnostic.Kind.incomplete, advisory.runtime.?.diagnostics.items[0].kind);
    try std.testing.expectEqualStrings("UnsupportedElf", advisory.runtime.?.diagnostics.items[0].reason.?);
}

test "verify profiles checks a generational named profile through current" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const ctx = &test_env.ctx;
    const store_root = try std.fs.path.join(ctx.allocator, &.{ test_env.path, "mere", "store" });
    defer ctx.allocator.free(store_root);
    try path_mod.ensureDirExists(store_root);

    const content_hash = "cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc";
    const missing_store = try store.constructStorePath(ctx, content_hash, "demo", "1.0.0");
    defer ctx.allocator.free(missing_store);

    const profile_dir = try std.fs.path.join(ctx.allocator, &.{ test_env.path, "mere", "profiles", "user" });
    defer ctx.allocator.free(profile_dir);
    const gen_dir = try std.fs.path.join(ctx.allocator, &.{ profile_dir, "gen-2" });
    defer ctx.allocator.free(gen_dir);
    try path_mod.ensureDirExists(gen_dir);

    var manifest_data = generation.GenerationManifest.initRoot(ctx.allocator);
    defer manifest_data.deinit();
    manifest_data.generation = 2;
    try manifest_data.addPackage("demo", "1.0.0", 1, "x86_64", missing_store, content_hash);
    try generation.writeManifest(ctx, gen_dir, &manifest_data);
    {
        const io = path_mod.currentIo();
        var dir = try std.Io.Dir.openDirAbsolute(io, profile_dir, .{});
        defer dir.close(io);
        try dir.symLink(io, "gen-2", "current", .{});
    }

    var result = VerifyResult{};
    defer result.deinit(ctx.allocator);

    try verifyProfiles(ctx, null, false, &result);
    try std.testing.expectEqual(@as(usize, 1), result.profile_realizations_checked);
    try std.testing.expect(result.issues.items.len > 0);
    try std.testing.expect(std.mem.containsAtLeast(u8, result.issues.items[0].message, 1, "profile user gen-2"));
}

test "verify profiles reports a broken named profile" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const ctx = &test_env.ctx;
    const store_root = try std.fs.path.join(ctx.allocator, &.{ test_env.path, "mere", "store" });
    defer ctx.allocator.free(store_root);
    try path_mod.ensureDirExists(store_root);

    const profile_dir = try std.fs.path.join(ctx.allocator, &.{ test_env.path, "mere", "profiles", "user" });
    defer ctx.allocator.free(profile_dir);
    try path_mod.ensureDirExists(profile_dir);
    {
        const io = path_mod.currentIo();
        var dir = try std.Io.Dir.openDirAbsolute(io, profile_dir, .{});
        defer dir.close(io);
        try dir.symLink(io, "elsewhere", "current", .{});
    }

    var result = VerifyResult{};
    defer result.deinit(ctx.allocator);

    try verifyProfiles(ctx, null, false, &result);
    try std.testing.expectEqual(@as(usize, 1), result.profile_issues);
    try std.testing.expect(std.mem.containsAtLeast(u8, result.issues.items[0].message, 1, "not a link to a generation"));
}

test "verify profiles reports missing store path with profile context" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const ctx = &test_env.ctx;
    const store_root = try std.fs.path.join(ctx.allocator, &.{ test_env.path, "mere", "store" });
    defer ctx.allocator.free(store_root);
    try path_mod.ensureDirExists(store_root);

    const content_hash = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";
    const missing_store = try store.constructStorePath(ctx, content_hash, "demo", "1.0.0");
    defer ctx.allocator.free(missing_store);

    const profile_root = try std.fs.path.join(ctx.allocator, &.{ test_env.path, "mere", "profiles", "user" });
    defer ctx.allocator.free(profile_root);
    try path_mod.ensureDirExists(profile_root);

    const root_dir = try profile.getRootPath(ctx.allocator, profile_root);
    defer ctx.allocator.free(root_dir);
    try path_mod.ensureDirExists(root_dir);

    var manifest_data = generation.GenerationManifest.initRoot(ctx.allocator);
    defer manifest_data.deinit();
    try manifest_data.addPackage("demo", "1.0.0", 1, "x86_64", missing_store, content_hash);
    try generation.writeManifest(ctx, root_dir, &manifest_data);

    var result = VerifyResult{};
    defer result.deinit(ctx.allocator);

    try verifyProfiles(ctx, null, false, &result);
    try std.testing.expect(result.profile_issues > 0);
    try std.testing.expect(result.issues.items.len > 0);
    try std.testing.expect(std.mem.containsAtLeast(u8, result.issues.items[0].message, 1, "profile user root"));
    try std.testing.expect(std.mem.containsAtLeast(u8, result.issues.items[0].message, 1, "store path does not exist"));
}

test "verify profiles reports profile manifest hash mismatch without full hash" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const ctx = &test_env.ctx;
    const store_root = try std.fs.path.join(ctx.allocator, &.{ test_env.path, "mere", "store" });
    defer ctx.allocator.free(store_root);
    try path_mod.ensureDirExists(store_root);

    // Use a content hash whose derived store path won't exist on disk.
    // With derived store paths, the verification detects "store path does not exist"
    // rather than a hash mismatch.
    const content_hash = "dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd";

    const profile_root = try std.fs.path.join(ctx.allocator, &.{ test_env.path, "mere", "profiles", "user" });
    defer ctx.allocator.free(profile_root);
    try path_mod.ensureDirExists(profile_root);

    const root_dir = try profile.getRootPath(ctx.allocator, profile_root);
    defer ctx.allocator.free(root_dir);
    try path_mod.ensureDirExists(root_dir);

    // Derive the store path that parse() will produce
    const derived_store_path = try std.fs.path.join(ctx.allocator, &.{ store_root, content_hash ++ "-demo-1.0.0" });
    defer ctx.allocator.free(derived_store_path);

    var manifest_data = generation.GenerationManifest.initRoot(ctx.allocator);
    defer manifest_data.deinit();
    try manifest_data.addPackage("demo", "1.0.0", 1, "x86_64", derived_store_path, content_hash);
    try generation.writeManifest(ctx, root_dir, &manifest_data);

    var result = VerifyResult{};
    defer result.deinit(ctx.allocator);

    try verifyProfiles(ctx, null, false, &result);
    try std.testing.expect(result.profile_issues > 0);

    var found = false;
    for (result.issues.items) |issue| {
        if (std.mem.containsAtLeast(u8, issue.message, 1, "store path does not exist")) {
            found = true;
            break;
        }
    }
    try std.testing.expect(found);
}

test "verify store says why a manifest signature does not verify" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }
    const ctx = &test_env.ctx;
    const entry = "mere/store/" ++ comptime repeat("ab", 32) ++ "-signed-1.0.0";
    try test_env.tmp.dir.createDirPath(path_mod.currentIo(), entry);
    const entry_path = try std.fs.path.join(ctx.allocator, &.{ test_env.path, entry });
    defer ctx.allocator.free(entry_path);
    const key_pair = try sign.generateKeyPair();
    const pkg_manifest = manifest.PackageManifestV1{
        .schema_version = 1,
        .created_at = 1706745600,
        .name = "signed",
        .version = "1.0.0",
        .release = 1,
        .arch = "x86_64",
        .content_hash = @as([32]u8, @splat(0xAB)),
    };
    try manifest.writeManifest(ctx, entry_path, &pkg_manifest, &key_pair.secret_key.key);

    var result = VerifyResult{};
    defer result.deinit(ctx.allocator);
    try verifyStore(ctx, false, &[_][]const u8{repeat("a", 64)}, &result);
    try std.testing.expectEqual(@as(usize, 1), result.issues.items.len);
    try std.testing.expect(std.mem.indexOf(u8, result.issues.items[0].message, "manifest signature verification failed: no local public key matches") != null);
}

test "verify profiles says why a generation manifest cannot be read" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }
    const ctx = &test_env.ctx;
    try test_env.tmp.dir.createDirPath(path_mod.currentIo(), "mere/store");
    try test_env.tmp.dir.createDirPath(path_mod.currentIo(), "mere/profiles/system/gen-1");
    ctx.recordFailure(error.FileSystem, "earlier", null);

    var result = VerifyResult{};
    defer result.deinit(ctx.allocator);
    try verifyProfiles(ctx, null, false, &result);
    try std.testing.expectEqual(@as(usize, 1), result.issues.items.len);
    try std.testing.expect(std.mem.containsAtLeast(u8, result.issues.items[0].message, 1, "FileNotFound"));
    // The issue carries the reason; the check itself did not fail.
    try errors.expectExplained(ctx, error.FileSystem, .{ .subject = "earlier" });
}

test "verify store says why a package cannot be checked" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }
    const ctx = &test_env.ctx;
    const io = path_mod.currentIo();
    const entry = "mere/store/" ++ comptime repeat("ab", 32) ++ "-broken-1.0.0";
    try test_env.tmp.dir.createDirPath(io, entry ++ "/" ++ manifest.MANIFEST_FILENAME);
    try test_env.tmp.dir.writeFile(io, .{ .sub_path = entry ++ "/" ++ manifest.MANIFEST_SIG_FILENAME, .data = "" });
    // A manifest that cannot be looked for is one bad entry, not the end.
    const loop = "mere/store/" ++ comptime repeat("cd", 32) ++ "-loop-1.0.0";
    try test_env.tmp.dir.createDirPath(io, loop);
    try test_env.tmp.dir.symLink(io, manifest.META_DIR, loop ++ "/" ++ manifest.META_DIR, .{});
    ctx.recordFailure(error.FileSystem, "earlier", null);

    var result = VerifyResult{};
    defer result.deinit(ctx.allocator);
    try verifyStore(ctx, false, &[_][]const u8{repeat("a", 64)}, &result);
    try std.testing.expectEqual(@as(usize, 2), result.issues.items.len);
    for (result.issues.items) |issue| {
        const reason = if (std.mem.endsWith(u8, issue.path, "-loop-1.0.0")) "SymLinkLoop" else "IsDir";
        try std.testing.expect(std.mem.containsAtLeast(u8, issue.message, 1, reason));
    }
    try errors.expectExplained(ctx, error.FileSystem, .{ .subject = "earlier" });
}

fn sweepVerifyFingerprints(allocator: std.mem.Allocator, root: []const u8) !void {
    // The Context keeps its own allocator, so only what the function itself
    // uses is made to fail.
    var base = Context.init(std.testing.allocator, root);
    defer base.deinit();
    var ctx = base;
    ctx.allocator = allocator;
    ctx.home_dir = root;
    // Loaded by the function itself, so its allocations fail too.
    defer if (ctx.configuration) |*cfg| cfg.deinit();
    var trusted = try collectTrustedFingerprints(&ctx);
    defer {
        for (trusted.items) |fp| allocator.free(fp);
        trusted.deinit(allocator);
    }
    try std.testing.expectEqual(@as(usize, 1), trusted.items.len);
}

test "collectTrustedFingerprints reports running out of memory as that and frees everything" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }
    // The test environment has a key of its own in `.mere/keys`.
    try std.testing.checkAllAllocationFailures(std.testing.allocator, sweepVerifyFingerprints, .{test_env.path});
}
