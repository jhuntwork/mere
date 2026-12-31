const std = @import("std");
const mere = @import("mere.zig");
const Context = mere.Context;
const config = @import("config.zig");
const Config = config.Config;
const RepoCache = @import("repocache.zig").RepoCache;
const repo_history = @import("repo_history.zig");
const sign = @import("sign.zig");
const kdl = @import("kdl.zig");
const path_mod = @import("path.zig");

pub fn createCaches(ctx: *Context, cfg: *const Config) !std.ArrayList(*RepoCache) {
    var repocaches: std.ArrayList(*RepoCache) = .empty;
    errdefer {
        for (repocaches.items) |rc| {
            rc.*.deinit();
            ctx.allocator.destroy(rc);
        }
        repocaches.deinit(ctx.allocator);
    }

    // Discover local dev repos first (priority 50, overlay on remote repos)
    try appendDiscoveredLocalRepoCaches(ctx, &repocaches);

    var repo_configs = try cfg.getFilteredAndSortedRepos(ctx.allocator);
    defer repo_configs.deinit(ctx.allocator);

    for (repo_configs.items) |repo_cfg_ptr| {
        const rc_ptr = try ctx.allocator.create(RepoCache);
        var appended = false;
        errdefer {
            if (!appended) ctx.allocator.destroy(rc_ptr);
        }

        rc_ptr.* = RepoCache.fromConfig(ctx, repo_cfg_ptr) catch |err| {
            return ctx.fail(err, repo_cfg_ptr.name, "failed to initialize repository cache");
        };
        errdefer {
            if (!appended) rc_ptr.*.deinit();
        }

        try repocaches.append(ctx.allocator, rc_ptr);
        appended = true;
    }

    return repocaches;
}

/// Explain an empty repository set before it surfaces later as a missing
/// package: either the root was never initialized, or its configuration names
/// no enabled repository. The details end with what to do about it.
pub fn requireRepositories(ctx: *Context, caches: []const *RepoCache) error{NoRepositories}!void {
    if (caches.len > 0) return;

    const fallback = "no repository is configured or discovered";
    const config_path = config.getSystemConfigPath(ctx) catch return ctx.fail(error.NoRepositories, "repositories", fallback);
    defer ctx.allocator.free(config_path);
    if (entryExists(config_path)) {
        return ctx.fail(error.NoRepositories, config_path, "this configuration names no enabled repository; add one to it");
    }

    const store_path = std.fs.path.join(ctx.allocator, &.{ ctx.root_path, "mere", "store" }) catch return ctx.fail(error.NoRepositories, config_path, fallback);
    defer ctx.allocator.free(store_path);
    if (!entryExists(store_path)) {
        return ctx.failWith(error.NoRepositories, .{ .code = .root_not_initialized, .subject = ctx.root_path }, "this root has not been initialized", .{});
    }
    return ctx.failWith(error.NoRepositories, .{ .code = .root_not_initialized, .subject = config_path }, "this root has no repository configuration; 'store init' adds the official repository", .{});
}

/// True when something exists at `path`. An entry that cannot be checked
/// counts as present, so the caller does not claim it is missing.
fn entryExists(path: []const u8) bool {
    std.Io.Dir.accessAbsolute(path_mod.currentIo(), path, .{}) catch |err| return err != error.FileNotFound;
    return true;
}

test "requireRepositories explains an uninitialized root, a missing config and an empty one" {
    const testing = std.testing;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(path_mod.currentIo(), &root_buf);
    const root = root_buf[0..root_len];
    var ctx = Context.init(testing.allocator, root);
    defer ctx.deinit();
    const none = [_]*RepoCache{};

    try testing.expectError(error.NoRepositories, requireRepositories(&ctx, &none));
    var diag = ctx.getDiagnosticContext();
    try testing.expectEqualStrings(root, diag.subject.?);
    try testing.expect(std.mem.indexOf(u8, diag.details.?, "has not been initialized") != null);
    try testing.expectEqual(@as(?anyerror, error.NoRepositories), diag.err);
    try testing.expectEqual(mere.errors.Code.root_not_initialized, diag.code.?);

    const store_path = try std.fs.path.join(testing.allocator, &.{ root, "mere", "store" });
    defer testing.allocator.free(store_path);
    try path_mod.ensureDirExists(store_path);
    try testing.expectError(error.NoRepositories, requireRepositories(&ctx, &none));
    diag = ctx.getDiagnosticContext();
    try testing.expect(std.mem.endsWith(u8, diag.subject.?, "config.kdl"));
    try testing.expect(std.mem.indexOf(u8, diag.details.?, "no repository configuration") != null);

    const config_path = try std.fs.path.join(testing.allocator, &.{ root, "mere", "config.kdl" });
    defer testing.allocator.free(config_path);
    try tmp.dir.writeFile(path_mod.currentIo(), .{ .sub_path = "mere/config.kdl", .data = "" });
    try testing.expectError(error.NoRepositories, requireRepositories(&ctx, &none));
    diag = ctx.getDiagnosticContext();
    try testing.expectEqualStrings(config_path, diag.subject.?);
    try testing.expect(std.mem.indexOf(u8, diag.details.?, "names no enabled repository") != null);
}

fn resolveUserTrustedKdlPath(
    allocator: std.mem.Allocator,
    home_dir: ?[]const u8,
) ![]const u8 {
    const home = home_dir orelse return error.InvalidConfig;
    return std.fs.path.join(allocator, &.{ home, ".mere", "trusted.kdl" });
}

fn userTrustedKdlPath(ctx: *Context) ![]const u8 {
    const home_env = if (ctx.home_dir == null)
        if (std.c.getenv("HOME")) |value| std.mem.span(value) else null
    else
        null;
    return resolveUserTrustedKdlPath(ctx.allocator, ctx.home_dir orelse home_env);
}

/// The fingerprints of the keys this user trusts for local repositories: their
/// own `mere.pub`, and those in `~/.mere/trusted.kdl`. A trust file that cannot
/// be used, or an entry in it, is reported and trusts nothing. The caller owns
/// the list and its strings.
pub fn loadTrustedFingerprints(ctx: *Context) !std.ArrayList([]const u8) {
    var fingerprints: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (fingerprints.items) |fp| ctx.allocator.free(fp);
        fingerprints.deinit(ctx.allocator);
    }

    if (ctx.home_dir) |home| {
        const default_pub_path = try std.fs.path.join(ctx.allocator, &.{ home, ".mere", "keys", "mere.pub" });
        defer ctx.allocator.free(default_pub_path);

        const prior_record = ctx.diagnostic_context;
        if (sign.PublicKey.loadFromFile(ctx, default_pub_path)) |pub_key| {
            const fp = try pub_key.fingerprint(ctx.allocator);
            errdefer ctx.allocator.free(fp);
            try fingerprints.append(ctx.allocator, fp);
        } else |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            // Having no key of one's own is not a failure.
            ctx.debug("~/.mere/keys/mere.pub is not trusted: {s}", .{ctx.reasonFor(err)});
            ctx.diagnostic_context = prior_record;
        }
    }

    const auto_trusted_count = fingerprints.items.len;

    const trusted_path = userTrustedKdlPath(ctx) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        ctx.debug("failed to get trusted.kdl path: {}", .{err});
        return fingerprints;
    };
    defer ctx.allocator.free(trusted_path);

    try appendTrustFileFingerprints(ctx, trusted_path, &fingerprints);

    const from_trusted_kdl = fingerprints.items.len - auto_trusted_count;
    ctx.debug("loaded {d} trusted fingerprints total ({d} from trusted.kdl)", .{ fingerprints.items.len, from_trusted_kdl });
    return fingerprints;
}

/// Add the fingerprints in the user's trust file to `fingerprints`. A missing
/// file adds none. Anything else that keeps the file or an entry from being
/// used is reported once per command, and trusts nothing.
fn appendTrustFileFingerprints(ctx: *Context, trusted_path: []const u8, fingerprints: *std.ArrayList([]const u8)) error{OutOfMemory}!void {
    const warnings: TrustFileWarnings = .{ .ctx = ctx, .path = trusted_path, .reported = ctx.trust_file_reported };
    defer ctx.trust_file_reported = true;

    const io = path_mod.currentIo();
    const file = std.Io.Dir.openFileAbsolute(io, trusted_path, .{}) catch |err| {
        if (err != error.FileNotFound) warnings.unusable("cannot open it: {s}", .{@errorName(err)});
        return;
    };
    defer file.close(io);

    const stat = file.stat(io) catch |err| return warnings.unusable("cannot examine it: {s}", .{@errorName(err)});
    if (stat.size > max_trust_file_size) return warnings.unusable("it is larger than {d} bytes", .{max_trust_file_size});

    const content = try ctx.allocator.alloc(u8, @intCast(stat.size));
    defer ctx.allocator.free(content);
    const bytes_read = file.readPositionalAll(io, content, 0) catch |err| return warnings.unusable("cannot read it: {s}", .{@errorName(err)});
    if (bytes_read != content.len) return warnings.unusable("it changed while it was being read", .{});

    var problem: ?[]const u8 = null;
    var nodes = kdl.parseDocumentDetailed(ctx.allocator, content, &problem) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return warnings.unusable("it is not valid KDL: {s}", .{problem orelse @errorName(err)});
    };
    defer {
        for (nodes.items) |*node| node.deinit();
        nodes.deinit(ctx.allocator);
    }

    for (nodes.items) |node| {
        if (!std.mem.eql(u8, node.name, "trusted-fingerprint")) {
            warnings.warn("\"{s}\" is not \"trusted-fingerprint\", so it is ignored", .{node.name});
            continue;
        }
        const fingerprint = node.getFirstArgString() orelse {
            warnings.warn("a trusted-fingerprint names no fingerprint, so it is ignored", .{});
            continue;
        };
        if (!isFingerprint(fingerprint)) {
            warnings.warn("the fingerprint \"{s}\" is not 64 hexadecimal digits, so it is ignored", .{fingerprint});
            continue;
        }
        if (node.arguments.items.len > 1) {
            warnings.warn("a trusted-fingerprint has several values, and only the first is used", .{});
        }
        const owned = try std.ascii.allocLowerString(ctx.allocator, fingerprint);
        errdefer ctx.allocator.free(owned);
        try fingerprints.append(ctx.allocator, owned);
    }
}

const max_trust_file_size = 1024 * 1024;

fn isFingerprint(text: []const u8) bool {
    if (text.len != 64) return false;
    for (text) |char| if (!std.ascii.isHex(char)) return false;
    return true;
}

/// Reports what is wrong with the trust file. A command may load the file
/// several times, and warns only the first; later loads log under --verbose.
const TrustFileWarnings = struct {
    ctx: *Context,
    path: []const u8,
    reported: bool,

    /// The whole file is not used, because of what `fmt` says.
    fn unusable(self: TrustFileWarnings, comptime fmt: []const u8, args: anytype) void {
        self.warn("the keys in it are not trusted (" ++ fmt ++ ")", args);
    }

    fn warn(self: TrustFileWarnings, comptime fmt: []const u8, args: anytype) void {
        const values = .{self.path} ++ args;
        if (self.reported) return self.ctx.debug("{s}: " ++ fmt, values);
        mere.ui.emit.logFmtSeverity(self.ctx, null, .warn, "{s}: " ++ fmt, values);
    }
};

/// Discover local dev repos under /mere/dev/repo/ and append them as
/// RepoCaches directly. This avoids injecting them into the Config (which
/// caused name collisions with remote repos of the same name). Local repos
/// get priority 50 so they overlay remote repos during resolution.
fn appendDiscoveredLocalRepoCaches(ctx: *Context, repocaches: *std.ArrayList(*RepoCache)) !void {
    var trusted_fps = try loadTrustedFingerprints(ctx);
    defer {
        for (trusted_fps.items) |fp| ctx.allocator.free(fp);
        trusted_fps.deinit(ctx.allocator);
    }

    var loaded_keys = try sign.loadAllKeys(ctx);
    defer {
        for (loaded_keys.items) |*key| key.deinit(ctx.allocator);
        loaded_keys.deinit(ctx.allocator);
    }

    const repos_dir_path = try std.fs.path.join(ctx.allocator, &.{ ctx.root_path, "mere", "dev", "repo" });
    defer ctx.allocator.free(repos_dir_path);

    var repos_dir = std.Io.Dir.openDirAbsolute(path_mod.currentIo(), repos_dir_path, .{ .iterate = true }) catch |err| {
        ctx.debug("local repos directory not found: {s} ({s})", .{ repos_dir_path, @errorName(err) });
        return;
    };
    defer repos_dir.close(path_mod.currentIo());

    var iter = repos_dir.iterate();
    while (try iter.next(path_mod.currentIo())) |entry| {
        if (entry.kind != .directory) continue;

        const repo_name = entry.name;
        const repo_dir_path = try std.fs.path.join(ctx.allocator, &.{ repos_dir_path, repo_name });
        defer ctx.allocator.free(repo_dir_path);

        // Flat layout: repo.db at root
        const active_db_path = try std.fs.path.join(ctx.allocator, &.{ repo_dir_path, repo_history.REPO_DB_FILENAME });
        defer ctx.allocator.free(active_db_path);
        const active_sig_path = try std.fs.path.join(ctx.allocator, &.{ repo_dir_path, repo_history.REPO_SIG_FILENAME });
        defer ctx.allocator.free(active_sig_path);

        std.Io.Dir.accessAbsolute(path_mod.currentIo(), active_db_path, .{}) catch |err| {
            ctx.debug("skipping local repo {s}: cannot use its db ({s})", .{ repo_name, @errorName(err) });
            continue;
        };
        std.Io.Dir.accessAbsolute(path_mod.currentIo(), active_sig_path, .{}) catch |err| {
            ctx.debug("skipping local repo {s}: cannot use its db signature ({s})", .{ repo_name, @errorName(err) });
            continue;
        };

        if (trusted_fps.items.len == 0) {
            ctx.debug("skipping local repo {s}: no trusted fingerprints configured", .{repo_name});
            continue;
        }

        const prior_record = ctx.diagnostic_context;
        var verify_result = sign.verifyWithTrustedFingerprints(ctx, active_db_path, active_sig_path, trusted_fps.items, loaded_keys.items) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            ctx.debug("skipping local repo {s}: signature verification failed: {s}", .{ repo_name, ctx.reasonFor(err) });
            ctx.diagnostic_context = prior_record;
            continue;
        };
        verify_result.deinit(ctx.allocator);

        // Build a file:// URL pointing at the directory containing repo.db
        const url = try ctx.allocator.print("file://{s}", .{repo_dir_path});
        defer ctx.allocator.free(url);

        try repocaches.ensureUnusedCapacity(ctx.allocator, 1);
        const rc_ptr = try ctx.allocator.create(RepoCache);
        rc_ptr.* = RepoCache.init(ctx, repo_name, url, trusted_fps.items, 50) catch |err| {
            ctx.allocator.destroy(rc_ptr);
            if (err == error.OutOfMemory) return error.OutOfMemory;
            ctx.debug("skipping local repo {s}: {s}", .{ repo_name, ctx.reasonFor(err) });
            ctx.diagnostic_context = prior_record;
            continue;
        };
        repocaches.appendAssumeCapacity(rc_ptr);
        ctx.debug("discovered local repo overlay: {s}", .{repo_name});
    }
}

pub fn loadConfig(ctx: *Context) !Config {
    return try config.loadConfig(ctx);
}

test "loadTrustedFingerprints loads fingerprints from trusted.kdl" {
    var test_env = try @import("test_helpers.zig").createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const auto_pub_path = try std.fs.path.join(test_env.ctx.allocator, &.{ test_env.path, ".mere", "keys", "mere.pub" });
    defer test_env.ctx.allocator.free(auto_pub_path);
    std.Io.Dir.deleteFileAbsolute(path_mod.currentIo(), auto_pub_path) catch {};

    const mere_dir = try std.fs.path.join(test_env.ctx.allocator, &.{ test_env.path, ".mere" });
    defer test_env.ctx.allocator.free(mere_dir);
    try path_mod.ensureDirExists(mere_dir);

    const trusted_path = try std.fs.path.join(test_env.ctx.allocator, &.{ mere_dir, "trusted.kdl" });
    defer test_env.ctx.allocator.free(trusted_path);

    const trusted_content =
        \\trusted-fingerprint "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
        \\trusted-fingerprint "fedcba9876543210fedcba9876543210fedcba9876543210fedcba9876543210"
    ;

    const file = try std.Io.Dir.createFileAbsolute(path_mod.currentIo(), trusted_path, .{});
    try file.writeStreamingAll(path_mod.currentIo(), trusted_content);
    file.close(path_mod.currentIo());

    var fingerprints = try loadTrustedFingerprints(&test_env.ctx);
    defer {
        for (fingerprints.items) |fp| test_env.ctx.allocator.free(fp);
        fingerprints.deinit(test_env.ctx.allocator);
    }

    try std.testing.expectEqual(@as(usize, 2), fingerprints.items.len);
    try std.testing.expectEqualStrings("0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef", fingerprints.items[0]);
    try std.testing.expectEqualStrings("fedcba9876543210fedcba9876543210fedcba9876543210fedcba9876543210", fingerprints.items[1]);
}

test "loadTrustedFingerprints returns empty list when file missing" {
    var test_env = try @import("test_helpers.zig").createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const auto_pub_path = try std.fs.path.join(test_env.ctx.allocator, &.{ test_env.path, ".mere", "keys", "mere.pub" });
    defer test_env.ctx.allocator.free(auto_pub_path);
    std.Io.Dir.deleteFileAbsolute(path_mod.currentIo(), auto_pub_path) catch {};

    var fingerprints = try loadTrustedFingerprints(&test_env.ctx);
    defer fingerprints.deinit(test_env.ctx.allocator);

    try std.testing.expectEqual(@as(usize, 0), fingerprints.items.len);
}

test "loadTrustedFingerprints does not leak the mere.pub fingerprint if appending it fails" {
    // Regression: pub_key.fingerprint(allocator) allocates the fingerprint string,
    // then a separate fingerprints.append() call could fail (OOM) before that string
    // was ever added to the list the function's own errdefer cleans up - orphaning it.
    // createTestEnv sets up a real mere.pub. Several allocations in this function sit
    // behind a catch-and-degrade-gracefully branch rather than propagating an error, so
    // rather than guess which fail_index actually causes an overall failure, scan every
    // one - a fixed index guess previously landed on a resilient branch and silently
    // leaked the *test's own* discarded successful result instead of exercising the bug.
    var test_env = try @import("test_helpers.zig").createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const real_allocator = test_env.ctx.allocator;

    var counting_allocator = std.testing.FailingAllocator.init(real_allocator, .{});
    test_env.ctx.allocator = counting_allocator.allocator();
    var warm = try loadTrustedFingerprints(&test_env.ctx);
    try std.testing.expectEqual(@as(usize, 1), warm.items.len);
    for (warm.items) |fp| test_env.ctx.allocator.free(fp);
    warm.deinit(test_env.ctx.allocator);
    test_env.ctx.allocator = real_allocator;
    const total_allocs = counting_allocator.alloc_index;

    var idx: usize = 0;
    while (idx < total_allocs) : (idx += 1) {
        var failing_allocator = std.testing.FailingAllocator.init(real_allocator, .{ .fail_index = idx });
        test_env.ctx.allocator = failing_allocator.allocator();
        const result = loadTrustedFingerprints(&test_env.ctx);
        test_env.ctx.allocator = real_allocator;

        if (result) |*fps| {
            var mutable_fps = fps.*;
            for (mutable_fps.items) |fp| real_allocator.free(fp);
            mutable_fps.deinit(real_allocator);
        } else |_| {}
    }
}

test "loadTrustedFingerprints does not double-free the trusted.kdl buffer on a late allocation failure" {
    // Regression: the trusted.kdl content buffer was freed by both an errdefer
    // registered right after allocating it and a second, redundant unconditional
    // defer registered later - any error after the second defer (e.g. the loop's
    // dupe/append failing) freed it twice. Targets exactly the last allocation of a
    // fully successful run (the loop's append, for a single-entry trusted.kdl) since
    // that's precisely what surfaced the double free originally; deliberately not a
    // broader scan from index 0, since kdl.parseDocument's own OOM cleanup path has
    // a separate, real crash bug (segfault) that's out of scope here.
    var test_env = try @import("test_helpers.zig").createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const auto_pub_path = try std.fs.path.join(test_env.ctx.allocator, &.{ test_env.path, ".mere", "keys", "mere.pub" });
    defer test_env.ctx.allocator.free(auto_pub_path);
    std.Io.Dir.deleteFileAbsolute(path_mod.currentIo(), auto_pub_path) catch {};

    const mere_dir = try std.fs.path.join(test_env.ctx.allocator, &.{ test_env.path, ".mere" });
    defer test_env.ctx.allocator.free(mere_dir);
    try path_mod.ensureDirExists(mere_dir);

    const trusted_path = try std.fs.path.join(test_env.ctx.allocator, &.{ mere_dir, "trusted.kdl" });
    defer test_env.ctx.allocator.free(trusted_path);

    const trusted_content =
        \\trusted-fingerprint "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
    ;
    const file = try std.Io.Dir.createFileAbsolute(path_mod.currentIo(), trusted_path, .{});
    try file.writeStreamingAll(path_mod.currentIo(), trusted_content);
    file.close(path_mod.currentIo());

    const real_allocator = test_env.ctx.allocator;

    var counting_allocator = std.testing.FailingAllocator.init(real_allocator, .{});
    test_env.ctx.allocator = counting_allocator.allocator();
    var warm = try loadTrustedFingerprints(&test_env.ctx);
    try std.testing.expectEqual(@as(usize, 1), warm.items.len);
    for (warm.items) |fp| test_env.ctx.allocator.free(fp);
    warm.deinit(test_env.ctx.allocator);
    test_env.ctx.allocator = real_allocator;
    const total_allocs = counting_allocator.alloc_index;

    var failing_allocator = std.testing.FailingAllocator.init(real_allocator, .{ .fail_index = total_allocs - 1 });
    test_env.ctx.allocator = failing_allocator.allocator();
    defer test_env.ctx.allocator = real_allocator;

    const result = loadTrustedFingerprints(&test_env.ctx);
    if (result) |*fps| {
        var mutable_fps = fps.*;
        for (mutable_fps.items) |fp| real_allocator.free(fp);
        mutable_fps.deinit(real_allocator);
    } else |_| {}
}

test "resolveUserTrustedKdlPath uses provided home directory" {
    const path_value = try resolveUserTrustedKdlPath(std.testing.allocator, "/tmp/test-home");
    defer std.testing.allocator.free(path_value);

    try std.testing.expectEqualStrings("/tmp/test-home/.mere/trusted.kdl", path_value);
}

test "resolveUserTrustedKdlPath errors when home directory missing" {
    try std.testing.expectError(error.InvalidConfig, resolveUserTrustedKdlPath(std.testing.allocator, null));
}

/// Fails one allocation and then recovers, so that nothing after it reports
/// the failure in place of the code that saw it.
const FailOnce = struct {
    countdown: ?usize = null,

    fn allocator(self: *FailOnce) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn alloc(ptr: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *FailOnce = @ptrCast(@alignCast(ptr));
        if (self.countdown) |left| {
            self.countdown = if (left == 0) null else left - 1;
            if (left == 0) return null;
        }
        return std.testing.allocator.rawAlloc(len, alignment, ra);
    }
    fn resize(_: *anyopaque, memory: []u8, alignment: std.mem.Alignment, len: usize, ra: usize) bool {
        return std.testing.allocator.rawResize(memory, alignment, len, ra);
    }
    fn remap(_: *anyopaque, memory: []u8, alignment: std.mem.Alignment, len: usize, ra: usize) ?[*]u8 {
        return std.testing.allocator.rawRemap(memory, alignment, len, ra);
    }
    fn free(_: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ra: usize) void {
        std.testing.allocator.rawFree(memory, alignment, ra);
    }
};

test "appendDiscoveredLocalRepoCaches finds valid repositories" {
    var test_env = try @import("test_helpers.zig").createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const repo_root = try std.fs.path.join(test_env.ctx.allocator, &.{ test_env.path, "mere", "dev", "repo", "testrepo" });
    defer test_env.ctx.allocator.free(repo_root);
    try path_mod.ensureDirExists(repo_root);

    const db_path = try std.fs.path.join(test_env.ctx.allocator, &.{ repo_root, "repo.db" });
    defer test_env.ctx.allocator.free(db_path);
    const db_file = try std.Io.Dir.createFileAbsolute(path_mod.currentIo(), db_path, .{});
    try db_file.writeStreamingAll(path_mod.currentIo(), "dummy db content");
    db_file.close(path_mod.currentIo());

    const keypair = try sign.generateKeyPair();
    const secret_key_path = try std.fs.path.join(test_env.ctx.allocator, &.{ test_env.path, "testrepo.key" });
    defer test_env.ctx.allocator.free(secret_key_path);
    try keypair.secret_key.saveToFile(&test_env.ctx, secret_key_path);

    const user_keys_dir = try std.fs.path.join(test_env.ctx.allocator, &.{ test_env.path, ".mere", "keys" });
    defer test_env.ctx.allocator.free(user_keys_dir);
    try path_mod.ensureDirExists(user_keys_dir);
    const pubkey_path = try std.fs.path.join(test_env.ctx.allocator, &.{ user_keys_dir, "testrepo.pub" });
    defer test_env.ctx.allocator.free(pubkey_path);
    try keypair.public_key.saveToFile(&test_env.ctx, pubkey_path);

    const fingerprint = try keypair.public_key.fingerprint(test_env.ctx.allocator);
    defer test_env.ctx.allocator.free(fingerprint);
    const trusted_path = try std.fs.path.join(test_env.ctx.allocator, &.{ test_env.path, ".mere", "trusted.kdl" });
    defer test_env.ctx.allocator.free(trusted_path);
    {
        const trusted_file = try std.Io.Dir.createFileAbsolute(path_mod.currentIo(), trusted_path, .{});
        const line = try test_env.ctx.allocator.print("trusted-fingerprint \"{s}\"\n", .{fingerprint});
        defer test_env.ctx.allocator.free(line);
        try trusted_file.writeStreamingAll(path_mod.currentIo(), line);
        trusted_file.close(path_mod.currentIo());
    }

    const sig_path = try std.fs.path.join(test_env.ctx.allocator, &.{ repo_root, "repo.db.sig" });
    defer test_env.ctx.allocator.free(sig_path);
    test_env.ctx.signing_key_path = secret_key_path;
    _ = try sign.writeSignatureFileWithResolver(&test_env.ctx, db_path, sig_path, null, null);

    var repocaches: std.ArrayList(*RepoCache) = .empty;
    defer {
        for (repocaches.items) |rc| {
            rc.*.deinit();
            test_env.ctx.allocator.destroy(rc);
        }
        repocaches.deinit(test_env.ctx.allocator);
    }

    try appendDiscoveredLocalRepoCaches(&test_env.ctx, &repocaches);

    try std.testing.expectEqual(@as(usize, 1), repocaches.items.len);
    try std.testing.expectEqualStrings("testrepo", repocaches.items[0].name);
    try std.testing.expectEqual(@as(u8, 50), repocaches.items[0].priority);
    try std.testing.expect(repocaches.items[0].is_local);

    // Running out of memory is reported; it does not hide the repository.
    var failed: usize = 0;
    var index: usize = 0;
    while (true) : (index += 1) {
        var failing = FailOnce{};
        var ctx = @import("mere.zig").Context.init(failing.allocator(), test_env.path);
        defer ctx.deinit();
        ctx.home_dir = test_env.ctx.home_dir;
        failing.countdown = index;
        var found: std.ArrayList(*RepoCache) = .empty;
        defer {
            for (found.items) |rc| {
                rc.deinit();
                ctx.allocator.destroy(rc);
            }
            found.deinit(ctx.allocator);
        }
        if (appendDiscoveredLocalRepoCaches(&ctx, &found)) |_| {
            try std.testing.expectEqual(@as(usize, 1), found.items.len);
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            failed += 1;
        }
        if (failing.countdown != null) break;
    }
    try std.testing.expect(failed > 0);
}

test "appendDiscoveredLocalRepoCaches skips directories without db" {
    var test_env = try @import("test_helpers.zig").createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const repos_dir = try std.fs.path.join(test_env.ctx.allocator, &.{ test_env.path, "mere", "dev", "repo", "invalid" });
    defer test_env.ctx.allocator.free(repos_dir);
    try path_mod.ensureDirExists(repos_dir);

    var repocaches: std.ArrayList(*RepoCache) = .empty;
    defer repocaches.deinit(test_env.ctx.allocator);

    try appendDiscoveredLocalRepoCaches(&test_env.ctx, &repocaches);
    try std.testing.expectEqual(@as(usize, 0), repocaches.items.len);
}

test "a local repository that cannot be checked is skipped without explaining a later failure" {
    if (std.os.linux.geteuid() == 0) return error.SkipZigTest;
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }
    const ctx = &test_env.ctx;
    const io = path_mod.currentIo();
    try test_env.tmp.dir.createDirPath(io, "mere/dev/repo/foo");
    try test_env.tmp.dir.writeFile(io, .{ .sub_path = "mere/dev/repo/foo/repo.db", .data = "db" });
    const file = try test_env.tmp.dir.createFile(io, "mere/dev/repo/foo/repo.db.sig", .{ .permissions = .fromMode(0) });
    file.close(io);
    try test_env.tmp.dir.createDirPath(io, "mere/keys");
    try test_env.tmp.dir.writeFile(io, .{ .sub_path = "mere/keys/cut.pub", .data = "MEREKEY" });

    var probe = th.LogProbe{ .needle = "cut.pub cannot be used" };
    ctx.setEmitter(&probe.emitter);
    var repocaches: std.ArrayList(*RepoCache) = .empty;
    defer repocaches.deinit(ctx.allocator);
    try appendDiscoveredLocalRepoCaches(ctx, &repocaches);
    try std.testing.expectEqual(@as(usize, 0), repocaches.items.len);
    try std.testing.expect(ctx.diagnostic_context == null);
    // The command goes on to load the keys itself, without warning again.
    var keys = try sign.loadAllKeys(ctx);
    defer {
        for (keys.items) |*key| key.deinit(ctx.allocator);
        keys.deinit(ctx.allocator);
    }
    try std.testing.expectEqual(@as(usize, 1), probe.seen);
}

test "a trusted.kdl that cannot be used is reported, and the rest of it still counts" {
    const th = @import("test_helpers.zig");
    var env = try th.createTestEnv();
    defer {
        env.cleanup();
        std.testing.allocator.destroy(env);
    }
    const ctx = &env.ctx;
    const io = path_mod.currentIo();
    try env.tmp.dir.deleteFile(io, ".mere/keys/mere.pub");
    const good = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";

    const Case = struct { data: ?[]const u8, warning: []const u8, trusted: usize };
    for ([_]Case{
        .{ .data = null, .warning = "cannot read it: IsDir", .trusted = 0 },
        .{ .data = "trusted-fingerprint \"" ++ good ++ "\"\nbroken {", .warning = "not valid KDL", .trusted = 0 },
        .{ .data = "trusted-fingerprints \"" ++ good ++ "\"", .warning = "\"trusted-fingerprints\"", .trusted = 0 },
        .{ .data = "trusted-fingerprint \"abc\"\ntrusted-fingerprint \"" ++ good ++ "\"", .warning = "\"abc\"", .trusted = 1 },
        .{ .data = "trusted-fingerprint \"g" ++ good[1..] ++ "\"", .warning = "64 hexadecimal digits", .trusted = 0 },
        .{ .data = "trusted-fingerprint\ntrusted-fingerprint \"" ++ good ++ "\"", .warning = "names no fingerprint", .trusted = 1 },
        .{ .data = "trusted-fingerprint \"" ++ good ++ "\" \"" ++ good ++ "\"", .warning = "only the first", .trusted = 1 },
    }) |case| {
        if (case.data) |data| {
            try env.tmp.dir.writeFile(io, .{ .sub_path = ".mere/trusted.kdl", .data = data });
        } else try env.tmp.dir.createDir(io, ".mere/trusted.kdl", .default_dir);
        defer if (case.data == null) env.tmp.dir.deleteDir(io, ".mere/trusted.kdl") catch {};

        ctx.trust_file_reported = false;
        var named = th.LogProbe{ .needle = ".mere/trusted.kdl" };
        ctx.setEmitter(&named.emitter);
        // A command may load the file several times, and warns only the first.
        for (0..2) |_| {
            var fingerprints = try loadTrustedFingerprints(ctx);
            defer {
                for (fingerprints.items) |fp| ctx.allocator.free(fp);
                fingerprints.deinit(ctx.allocator);
            }
            try std.testing.expectEqual(case.trusted, fingerprints.items.len);
        }
        try std.testing.expectEqual(@as(usize, 1), named.seen);

        ctx.trust_file_reported = false;
        var probe = th.LogProbe{ .needle = case.warning };
        ctx.setEmitter(&probe.emitter);
        var again = try loadTrustedFingerprints(ctx);
        for (again.items) |fp| ctx.allocator.free(fp);
        again.deinit(ctx.allocator);
        try std.testing.expectEqual(@as(usize, 1), probe.seen);
        // The warning must not explain a later failure.
        try std.testing.expect(ctx.diagnostic_context == null);
    }
}

test "a fingerprint in trusted.kdl may be written in capitals" {
    var env = try @import("test_helpers.zig").createTestEnv();
    defer {
        env.cleanup();
        std.testing.allocator.destroy(env);
    }
    const ctx = &env.ctx;
    try env.tmp.dir.deleteFile(path_mod.currentIo(), ".mere/keys/mere.pub");
    try env.tmp.dir.writeFile(path_mod.currentIo(), .{ .sub_path = ".mere/trusted.kdl", .data = "trusted-fingerprint \"0123456789ABCDEF0123456789ABCDEF0123456789ABCDEF0123456789ABCDEF\"" });
    var fingerprints = try loadTrustedFingerprints(ctx);
    defer {
        for (fingerprints.items) |fp| ctx.allocator.free(fp);
        fingerprints.deinit(ctx.allocator);
    }
    try std.testing.expectEqualStrings("0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef", fingerprints.items[0]);
}
