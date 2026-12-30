//! What is known about one package: the newest build the repositories
//! offer, with its description and what it needs and provides, and whether
//! it is installed in a profile.

const std = @import("std");
const builtin = @import("builtin");
const mere = @import("mere.zig");
const download = @import("download.zig");
const install = @import("install.zig");
const path = @import("path.zig");
const repo_sources = @import("repo_sources.zig");
const repo_sync = @import("repo_sync.zig");
const sign = @import("sign.zig");
const Repository = @import("repository.zig").Repository;
const ui = @import("ui/mod.zig");
const errors_mod = @import("errors.zig");
const package = @import("package.zig");
const version = @import("version.zig");

/// A resource a package needs or provides, such as a soname or a command,
/// with the kind of resource it is ("elf-needed", "bin", ...).
pub const Resource = struct {
    resource: []const u8,
    kind: []const u8,
};

/// The newest build of the package a repository offers.
pub const Offered = struct {
    repository: []const u8,
    version: []const u8,
    release: u32,
    arch: []const u8,
    /// Recorded by the build when the package's recipe has one; older
    /// builds have none.
    description: ?[]const u8 = null,
    url: ?[]const u8 = null,
    licenses: []const []const u8 = &.{},
    source_urls: []const []const u8 = &.{},
    needs: []const Resource = &.{},
    provides: []const Resource = &.{},
};

/// The package as it is installed in a profile.
pub const Installed = struct {
    profile: []const u8,
    version: []const u8,
    release: u32,
    requested: bool,
    /// The total size of the files in its store object, or null when the
    /// store object could not be read.
    size: ?u64,
};

/// What `lookup` found. Everything is allocated in `arena`.
pub const Info = struct {
    arena: std.heap.ArenaAllocator,
    name: []const u8 = "",
    /// Null when no repository that could be read offers the package for
    /// this architecture.
    offered: ?Offered = null,
    /// Repositories skipped because their metadata could not be read; a
    /// package missing from `offered` may be in one of them.
    skipped_repositories: usize = 0,
    /// Null when it is not installed in the profile.
    installed: ?Installed = null,

    pub fn create(allocator: std.mem.Allocator) !*Info {
        const info = try allocator.create(Info);
        info.* = .{ .arena = std.heap.ArenaAllocator.init(allocator) };
        return info;
    }

    pub fn destroy(self: *Info, allocator: std.mem.Allocator) void {
        self.arena.deinit();
        allocator.destroy(self);
    }
};

pub const Options = struct {
    /// The profile to look in for an installed copy.
    profile: []const u8 = "system",
    /// The profile was named by the caller. A default profile that does not
    /// exist means nothing is installed; a named one is an error.
    profile_named: bool = false,
    sync_policy: repo_sync.SyncPolicy = .automatic,
};

const target_arch = @tagName(builtin.target.cpu.arch);

/// Find what the repositories offer of `name` and whether it is installed.
/// Fails with PackageNotFound when it is neither offered nor installed.
pub fn lookup(ctx: *mere.Context, name: []const u8, client: download.TransferClient, options: Options) !*Info {
    const info = try Info.create(ctx.allocator);
    errdefer info.destroy(ctx.allocator);
    const a = info.arena.allocator();
    info.name = try a.dupe(u8, name);

    // What is installed is known without the repositories.
    info.installed = try findInstalled(ctx, a, name, options);

    const cfg = try ctx.getConfig();
    var repocaches = try repo_sources.createCaches(ctx, cfg);
    defer {
        for (repocaches.items) |rc| {
            rc.deinit();
            ctx.allocator.destroy(rc);
        }
        repocaches.deinit(ctx.allocator);
    }
    repo_sources.requireRepositories(ctx, repocaches.items) catch |err| {
        // An installed package is still worth describing without them.
        if (info.installed == null) return err;
        ctx.resetDiagnostics();
        return info;
    };

    var loaded_keys = try sign.loadAllKeys(ctx);
    defer {
        for (loaded_keys.items) |*key| key.deinit(ctx.allocator);
        loaded_keys.deinit(ctx.allocator);
    }
    var sync_result = try repo_sync.synchronize(ctx, repocaches.items, client, .{ .policy = options.sync_policy }, loaded_keys.items);
    defer sync_result.deinit(ctx.allocator);

    var readable: usize = 0;
    var best_priority: u8 = undefined;
    for (sync_result.outcomes.items) |outcome| {
        if (outcome.status != .ready) {
            skip(ctx, info, outcome.name, outcome.why());
            continue;
        }
        const rc = outcome.cache.?;
        const found = findOffered(ctx, a, rc.name, &rc.repository.?, name) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                skip(ctx, info, rc.name, ctx.reasonFor(err));
                continue;
            },
        };
        readable += 1;
        // The build the resolver would choose: the newest across every
        // repository, then the higher-priority repository's.
        const offered = found orelse continue;
        if (info.offered) |best| {
            const order = compareBuilds(offered, best) orelse continue;
            if (order == .lt or (order == .eq and rc.priority >= best_priority)) continue;
        }
        info.offered = offered;
        best_priority = rc.priority;
    }

    if (info.offered == null and info.installed == null) {
        const failure: Failure = .{ .profile = options.profile, .skipped = info.skipped_repositories };
        if (readable == 0) {
            return ctx.failWith(error.FileSystem, .{ .code = .no_metadata, .subject = ctx.root_path }, "every repository was skipped; see the warnings above", .{});
        }
        if (info.skipped_repositories > 0) {
            return ctx.failWith(error.NotInReadableRepositories, .{ .code = .package_not_found, .subject = name }, "{f}", .{failure});
        }
        return ctx.failWith(error.PackageNotFound, .{ .code = .package_not_found, .subject = name }, "{f}", .{failure});
    }
    // A repository that lacked the package recorded a failure; the
    // command did not fail.
    ctx.resetDiagnostics();
    return info;
}

/// The detail of a failure to find a package: where else it was not.
const Failure = struct {
    profile: []const u8,
    skipped: usize,

    pub fn format(self: Failure, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        try writer.print("and it is not installed in profile '{s}'", .{self.profile});
        if (self.skipped == 1) try writer.writeAll("; 1 repository could not be read");
        if (self.skipped > 1) try writer.print("; {d} repositories could not be read", .{self.skipped});
    }
};

fn skip(ctx: *mere.Context, info: *Info, repository: []const u8, detail: []const u8) void {
    ui.emit.logFmtSeverity(ctx, null, .warn, "repository {s} is unavailable ({s}); skipping it", .{ repository, detail });
    info.skipped_repositories += 1;
}

fn findInstalled(ctx: *mere.Context, a: std.mem.Allocator, name: []const u8, options: Options) !?Installed {
    var manifest_data = (install.loadInstalledManifest(ctx, options.profile) catch |err| switch (err) {
        error.ProfileNotFound => if (options.profile_named) return err else {
            ctx.resetDiagnostics();
            return null;
        },
        else => return err,
    }) orelse return null;
    defer manifest_data.deinit();

    for (manifest_data.packages.items) |pkg| {
        if (!std.mem.eql(u8, pkg.name, name)) continue;
        return .{
            .profile = try a.dupe(u8, options.profile),
            .version = try a.dupe(u8, pkg.version),
            .release = pkg.release,
            .requested = pkg.requested,
            .size = storeObjectSize(ctx.allocator, pkg.store_path) catch |err| blk: {
                ctx.debug("cannot measure {s}: {s}", .{ pkg.store_path, @errorName(err) });
                break :blk null;
            },
        };
    }
    return null;
}

fn findOffered(
    ctx: *mere.Context,
    a: std.mem.Allocator,
    repository_name: []const u8,
    repository: *const Repository,
    name: []const u8,
) !?Offered {
    var best: ?Offered = null;
    // A build for this architecture comes first, so one for "any" takes its
    // place only when it is newer.
    for ([_][]const u8{ target_arch, "any" }) |arch| {
        var pkg = repository.db.getLatestPackageByNameArch(ctx.allocator, name, arch) catch |err| switch (err) {
            error.PackageNotFound => continue,
            else => return err,
        };
        defer pkg.deinit();
        const offered = try describeBuild(ctx, a, repository_name, repository, &pkg, name);
        if (best == null or compareBuilds(offered, best.?) == .gt) best = offered;
    }
    return best;
}

/// How two builds of one package compare by version and release; null when
/// either version cannot be compared, which keeps the build found first.
fn compareBuilds(lhs: Offered, rhs: Offered) ?std.math.Order {
    const order = version.comparePackageVersions(lhs.version, lhs.release, rhs.version, rhs.release) catch return null;
    return switch (order) {
        .greater => .gt,
        .less => .lt,
        .equal => .eq,
    };
}

fn describeBuild(
    ctx: *mere.Context,
    a: std.mem.Allocator,
    repository_name: []const u8,
    repository: *const Repository,
    pkg: *const package.Package,
    name: []const u8,
) !Offered {
    var offered: Offered = .{
        .repository = try a.dupe(u8, repository_name),
        .version = try a.dupe(u8, pkg.version orelse ""),
        .release = pkg.release orelse 0,
        .arch = try a.dupe(u8, pkg.arch orelse ""),
    };

    const needs = try a.alloc(Resource, pkg.dependencies.items.len);
    for (pkg.dependencies.items, needs) |dep, *need| need.* = .{
        .resource = try a.dupe(u8, dep.resource),
        .kind = dep.dep_type.toString(),
    };
    std.mem.sort(Resource, needs, {}, resourceLessThan);
    offered.needs = needs;

    const provides = try a.alloc(Resource, pkg.provisions.items.len);
    for (pkg.provisions.items, provides) |prov, *provide| provide.* = .{
        .resource = try a.dupe(u8, prov.resource),
        .kind = prov.prov_type.toString(),
    };
    std.mem.sort(Resource, provides, {}, resourceLessThan);
    offered.provides = provides;

    const properties = try repository.db.getPackageProperties(ctx.allocator, pkg.name orelse name, offered.version, offered.release, offered.arch);
    if (properties) |json| {
        defer ctx.allocator.free(json);
        applyProperties(a, &offered, json) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            // The description is a courtesy: a build that recorded it in a
            // shape this version does not read still has everything else.
            else => ctx.debug("ignoring unreadable properties of {s}: {s}", .{ name, @errorName(err) }),
        };
    }
    return offered;
}

fn resourceLessThan(_: void, lhs: Resource, rhs: Resource) bool {
    return std.mem.lessThan(u8, lhs.resource, rhs.resource);
}

/// The fields of a package's properties this command shows. Builds record
/// them as JSON; fields it does not know are ignored.
const Properties = struct {
    description: ?[]const u8 = null,
    url: ?[]const u8 = null,
    licenses: []const []const u8 = &.{},
    source_urls: []const []const u8 = &.{},
};

fn applyProperties(a: std.mem.Allocator, offered: *Offered, json: []const u8) !void {
    const props = try std.json.parseFromSliceLeaky(Properties, a, json, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    });
    offered.description = props.description;
    offered.url = props.url;
    offered.licenses = props.licenses;
    offered.source_urls = props.source_urls;
}

/// The bytes a store object's files take: each file once however many
/// hard links name it, and each symbolic link by its own size, not its
/// target's.
pub fn storeObjectSize(allocator: std.mem.Allocator, store_path: []const u8) !u64 {
    const io = path.currentIo();
    var dir = try std.Io.Dir.openDirAbsolute(io, store_path, .{ .iterate = true });
    defer dir.close(io);
    var walker = try dir.walk(allocator);
    defer walker.deinit();
    // A store object is one directory tree on one file system, so the inode
    // alone names a file.
    var seen: std.AutoHashMapUnmanaged(std.Io.File.INode, void) = .empty;
    defer seen.deinit(allocator);
    var total: u64 = 0;
    while (try walker.next(io)) |entry| switch (entry.kind) {
        // Some file systems do not say what an entry is when listing it.
        .file, .sym_link, .unknown => {
            const stat = try dir.statFile(io, entry.path, .{ .follow_symlinks = false });
            if (stat.kind != .file and stat.kind != .sym_link) continue;
            if ((try seen.getOrPut(allocator, stat.inode)).found_existing) continue;
            total += stat.size;
        },
        else => {},
    };
    return total;
}

// Tests

const testing = std.testing;
const th = @import("test_helpers.zig");
const config_mod = @import("config.zig");
const generation = @import("generation.zig");
const repeat = @import("repeat.zig").repeat;

const TestBuild = struct { name: []const u8 = "openssl", version: []const u8, arch: []const u8 = target_arch };

/// A signed repository at `<root>/<name>` holding `builds`, each needing
/// and providing the same resources and with the same recorded
/// properties, which the root trusts and has configured at `priority`.
fn addTestRepo(test_env: *th.TestEnv, name: []const u8, priority: u8, builds: []const TestBuild) !void {
    const ctx = &test_env.ctx;
    if (ctx.configuration == null) ctx.configuration = config_mod.Config.init(ctx, ctx.allocator);

    const repo_dir = try std.fs.path.join(ctx.allocator, &.{ test_env.path, name });
    defer ctx.allocator.free(repo_dir);
    try path.ensureDirExists(repo_dir);
    const keypair = try sign.generateKeyPair();
    const key_path = try std.fs.path.join(ctx.allocator, &.{ repo_dir, "repo.key" });
    defer ctx.allocator.free(key_path);
    try keypair.secret_key.saveToFile(ctx, key_path);
    // Signing reads the key from the context, which does not own it.
    ctx.signing_key_path = key_path;
    defer ctx.signing_key_path = null;

    var repo = try Repository.init(ctx, repo_dir, false);
    defer repo.deinit();
    for (builds) |build| {
        var pkg = package.Package.init(ctx);
        defer pkg.deinit();
        pkg.name = try ctx.allocator.dupe(u8, build.name);
        pkg.version = try ctx.allocator.dupe(u8, build.version);
        pkg.release = 1;
        pkg.arch = try ctx.allocator.dupe(u8, build.arch);
        pkg.signature = try ctx.allocator.dupe(u8, "sig");
        pkg.content_hash = try ctx.allocator.print("hash-{s}-{s}-{s}", .{ build.name, build.version, build.arch });
        pkg.archive_hash = try ctx.allocator.dupe(u8, repeat("a", 64));
        try pkg.addDependency("libz.so.1", .elf_needed);
        try pkg.addDependency("libc.so", .elf_needed);
        try pkg.addProvision("libssl.so.3", .elf_soname);
        try pkg.addProvision("/usr/bin/openssl", .bin);
        _ = try repo.db.insertPackageTransaction(&pkg,
            \\{"description":"TLS library","url":"https://www.openssl.org/","licenses":["Apache-2.0"],"source_urls":[]}
        );
    }
    try repo.signDb();

    const user_keys_dir = try std.fs.path.join(ctx.allocator, &.{ test_env.path, ".mere", "keys" });
    defer ctx.allocator.free(user_keys_dir);
    try path.ensureDirExists(user_keys_dir);
    const pub_name = try ctx.allocator.print("{s}.pub", .{name});
    defer ctx.allocator.free(pub_name);
    const user_pub = try std.fs.path.join(ctx.allocator, &.{ user_keys_dir, pub_name });
    defer ctx.allocator.free(user_pub);
    try keypair.public_key.saveToFile(ctx, user_pub);

    var fps: std.ArrayList([]const u8) = .empty;
    try fps.append(ctx.allocator, try keypair.public_key.fingerprint(ctx.allocator));
    try ctx.configuration.?.repos.append(ctx.allocator, config_mod.RepoConfig{
        .name = try ctx.allocator.dupe(u8, name),
        .url = try ctx.allocator.print("file://{s}", .{repo_dir}),
        .priority = priority,
        .trusted_fingerprints = fps,
    });
}

/// A transfer client for tests: repositories are file:// and need none.
const TestClient = struct {
    dummy: th.DummyClient,
    vtable: download.TransferClient.VTable = .{ .download_file = th.dummy_download_file },

    fn client(self: *TestClient) download.TransferClient {
        return .{ .ptr = @ptrCast(&self.dummy), .vtable = &self.vtable };
    }
};

test "lookup reports what a repository offers and what a profile has installed" {
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        testing.allocator.destroy(test_env);
    }
    const ctx = &test_env.ctx;
    try addTestRepo(test_env, "test", 100, &.{ .{ .version = "3.6.4" }, .{ .version = "3.6.5" } });

    var test_client: TestClient = .{ .dummy = th.DummyClient.init(ctx.allocator) };
    defer test_client.dummy.deinit();
    const client = test_client.client();

    // The root has no system profile yet: nothing is installed.
    {
        const info = try lookup(ctx, "openssl", client, .{});
        defer info.destroy(ctx.allocator);
        const offered = info.offered.?;
        try testing.expectEqualStrings("test", offered.repository);
        try testing.expectEqualStrings("3.6.5", offered.version);
        try testing.expectEqualStrings("TLS library", offered.description.?);
        try testing.expectEqualStrings("Apache-2.0", offered.licenses[0]);
        try testing.expectEqual(@as(usize, 2), offered.needs.len);
        try testing.expectEqualStrings("libc.so", offered.needs[0].resource);
        try testing.expectEqualStrings("elf-needed", offered.needs[0].kind);
        try testing.expectEqualStrings("/usr/bin/openssl", offered.provides[0].resource);
        try testing.expectEqualStrings("bin", offered.provides[0].kind);
        try testing.expect(info.installed == null);
        try testing.expectEqual(@as(usize, 0), info.skipped_repositories);
    }

    // A named profile that does not exist is an error, not "not installed".
    try testing.expectError(error.ProfileNotFound, lookup(ctx, "openssl", client, .{ .profile = "work", .profile_named = true }));
    ctx.resetDiagnostics();

    // Install the older build in "work".
    try installForTest(test_env);
    {
        const info = try lookup(ctx, "openssl", client, .{ .profile = "work", .profile_named = true });
        defer info.destroy(ctx.allocator);
        try testing.expectEqualStrings("3.6.5", info.offered.?.version);
        const installed = info.installed.?;
        try testing.expectEqualStrings("work", installed.profile);
        try testing.expectEqualStrings("3.6.4", installed.version);
        try testing.expect(!installed.requested);
        try testing.expectEqual(@as(?u64, 10), installed.size);
    }

    // Neither offered nor installed.
    try testing.expectError(error.PackageNotFound, lookup(ctx, "no-such", client, .{ .profile = "work", .profile_named = true }));
    try testing.expectEqual(errors_mod.Code.package_not_found, ctx.getDiagnosticContext().code.?);
    ctx.resetDiagnostics();

    // A repository that cannot be read is skipped, and a package the others
    // lack is not said to be in no repository at all.
    try ctx.configuration.?.repos.append(ctx.allocator, config_mod.RepoConfig{
        .name = try ctx.allocator.dupe(u8, "gone"),
        .url = try ctx.allocator.print("file://{s}/no-such-repo", .{test_env.path}),
        // Tried before "test": lower numbers come first.
        .priority = 10,
        .trusted_fingerprints = .empty,
    });
    {
        const info = try lookup(ctx, "openssl", client, .{});
        defer info.destroy(ctx.allocator);
        try testing.expectEqualStrings("3.6.5", info.offered.?.version);
        try testing.expectEqual(@as(usize, 1), info.skipped_repositories);
    }
    try testing.expectError(error.NotInReadableRepositories, lookup(ctx, "no-such", client, .{}));
    const record = ctx.getDiagnosticContext();
    try testing.expectEqual(errors_mod.Code.package_not_found, record.code.?);
    try testing.expectEqualStrings("and it is not installed in profile 'system'; 1 repository could not be read", record.details.?);
    try testing.expectEqualStrings("package not found in the repositories that could be read", errors_mod.getUserFriendlyMessage(error.NotInReadableRepositories));
}

/// Install openssl 3.6.4 in the profile "work" of the test root, as a
/// dependency, its store object holding one file under two names.
fn installForTest(test_env: *th.TestEnv) !void {
    const ctx = &test_env.ctx;
    const store_object = try std.fs.path.join(ctx.allocator, &.{ test_env.path, "mere", "store", "hash-openssl-3.6.4-openssl-3.6.4" });
    defer ctx.allocator.free(store_object);
    try path.ensureDirExists(store_object);
    {
        const io = path.currentIo();
        var dir = try std.Io.Dir.openDirAbsolute(io, store_object, .{});
        defer dir.close(io);
        try dir.writeFile(io, .{ .sub_path = "openssl", .data = "0123456789" });
        try dir.hardLink("openssl", dir, "openssl-alias", io, .{});
    }
    const profile_root = try std.fs.path.join(ctx.allocator, &.{ test_env.path, "mere", "profiles", "work", "root" });
    defer ctx.allocator.free(profile_root);
    try path.ensureDirExists(profile_root);
    var manifest = generation.GenerationManifest.initRoot(ctx.allocator);
    defer manifest.deinit();
    try manifest.addPackageWithIntent("openssl", "3.6.4", 1, target_arch, store_object, "hash-openssl-3.6.4", false, null);
    try generation.writeManifest(ctx, profile_root, &manifest);
}

test "lookup offers the build the resolver would choose" {
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        testing.allocator.destroy(test_env);
    }
    const ctx = &test_env.ctx;
    // "main" is tried first, but "extra" has a newer openssl, for any
    // architecture; both have the same zlib.
    try addTestRepo(test_env, "main", 10, &.{ .{ .version = "3.6.5" }, .{ .name = "zlib", .version = "1.3" } });
    try addTestRepo(test_env, "extra", 20, &.{
        .{ .version = "3.6.5" },
        .{ .version = "3.7.0", .arch = "any" },
        .{ .name = "zlib", .version = "1.3" },
    });

    var test_client: TestClient = .{ .dummy = th.DummyClient.init(ctx.allocator) };
    defer test_client.dummy.deinit();
    const client = test_client.client();

    {
        const info = try lookup(ctx, "openssl", client, .{});
        defer info.destroy(ctx.allocator);
        const offered = info.offered.?;
        try testing.expectEqualStrings("3.7.0", offered.version);
        try testing.expectEqualStrings("any", offered.arch);
        try testing.expectEqualStrings("extra", offered.repository);
    }
    {
        // The same version in both: the higher-priority repository's.
        const info = try lookup(ctx, "zlib", client, .{});
        defer info.destroy(ctx.allocator);
        try testing.expectEqualStrings("main", info.offered.?.repository);
    }
}

test "lookup describes an installed package when no repository is configured" {
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        testing.allocator.destroy(test_env);
    }
    const ctx = &test_env.ctx;
    ctx.configuration = config_mod.Config.init(ctx, ctx.allocator);
    try installForTest(test_env);

    var test_client: TestClient = .{ .dummy = th.DummyClient.init(ctx.allocator) };
    defer test_client.dummy.deinit();
    const client = test_client.client();

    const info = try lookup(ctx, "openssl", client, .{ .profile = "work", .profile_named = true });
    defer info.destroy(ctx.allocator);
    try testing.expect(info.offered == null);
    try testing.expectEqualStrings("3.6.4", info.installed.?.version);

    // Not installed either: the missing repositories are the failure.
    try testing.expectError(error.NoRepositories, lookup(ctx, "curl", client, .{ .profile = "work", .profile_named = true }));
}

test "applyProperties reads what the build recorded and ignores the rest" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var offered: Offered = .{ .repository = "r", .version = "1", .release = 1, .arch = "x86_64" };
    try applyProperties(arena.allocator(), &offered,
        \\{"description":"TLS library","url":"https://example.org/","licenses":["Apache-2.0"],
        \\ "source_urls":["https://example.org/src.tar.xz"],"future_field":{"x":1}}
    );
    try testing.expectEqualStrings("TLS library", offered.description.?);
    try testing.expectEqualStrings("https://example.org/", offered.url.?);
    try testing.expectEqual(@as(usize, 1), offered.licenses.len);
    try testing.expectEqualStrings("Apache-2.0", offered.licenses[0]);
    try testing.expectEqualStrings("https://example.org/src.tar.xz", offered.source_urls[0]);

    var bare: Offered = .{ .repository = "r", .version = "1", .release = 1, .arch = "x86_64" };
    try applyProperties(arena.allocator(), &bare, "{}");
    try testing.expect(bare.description == null);
    try testing.expectEqual(@as(usize, 0), bare.licenses.len);
}

test "storeObjectSize counts each file once and does not follow links" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = path.currentIo();
    try tmp.dir.createDirPath(io, "usr/bin");
    try tmp.dir.writeFile(io, .{ .sub_path = "usr/bin/tool", .data = "0123456789" });
    try tmp.dir.writeFile(io, .{ .sub_path = "README", .data = "abc" });
    // A link to a large file outside counts as the link, not the target.
    try tmp.dir.symLink(io, "/dev/zero", "usr/bin/zero", .{});
    // A second name for the same file adds nothing.
    try tmp.dir.hardLink("usr/bin/tool", tmp.dir, "usr/bin/tool-alias", io, .{});

    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(io, &buf);
    const size = try storeObjectSize(testing.allocator, buf[0..len]);
    try testing.expectEqual(@as(u64, 10 + 3 + "/dev/zero".len), size);
}

test "lookup says why a repository that cannot be read is skipped" {
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        testing.allocator.destroy(test_env);
    }
    const ctx = &test_env.ctx;
    try addTestRepo(test_env, "main", 10, &.{ .{ .version = "3.6.4" }, .{ .version = "3.6.5" } });
    try addTestRepo(test_env, "extra", 20, &.{.{ .version = "3.6.4" }});
    {
        const repo_dir = try std.fs.path.join(ctx.allocator, &.{ test_env.path, "main" });
        defer ctx.allocator.free(repo_dir);
        const key_path = try std.fs.path.join(ctx.allocator, &.{ repo_dir, "repo.key" });
        defer ctx.allocator.free(key_path);
        ctx.signing_key_path = key_path;
        defer ctx.signing_key_path = null;
        var repo = try Repository.init(ctx, repo_dir, false);
        defer repo.deinit();
        try th.breakRow(repo.db, "packages", "2");
        try repo.signDb();
    }

    var test_client: TestClient = .{ .dummy = th.DummyClient.init(ctx.allocator) };
    defer test_client.dummy.deinit();
    var probe: th.LogProbe = .{ .needle = "repository main is unavailable (failed to read the repository database: " ++ th.broken_row_reason ++ ")" };
    ctx.setEmitter(&probe.emitter);
    const info = try lookup(ctx, "openssl", test_client.client(), .{});
    defer info.destroy(ctx.allocator);
    try testing.expectEqual(@as(usize, 1), probe.seen);
    try testing.expectEqual(@as(usize, 1), info.skipped_repositories);
    try testing.expectEqualStrings("extra", info.offered.?.repository);
}

test "lookup says why a repository is unavailable" {
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        testing.allocator.destroy(test_env);
    }
    const ctx = &test_env.ctx;
    try addTestRepo(test_env, "main", 10, &.{.{ .version = "3.6.4" }});
    try addTestRepo(test_env, "extra", 20, &.{.{ .version = "3.6.4" }});
    const signature = try std.fs.path.join(ctx.allocator, &.{ test_env.path, "main", "repo.db.sig" });
    defer ctx.allocator.free(signature);
    try std.Io.Dir.deleteFileAbsolute(mere.path.currentIo(), signature);

    var test_client: TestClient = .{ .dummy = th.DummyClient.init(ctx.allocator) };
    defer test_client.dummy.deinit();
    var probe: th.LogProbe = .{ .needle = "repository main is unavailable (failed to verify repository database signature: " };
    ctx.setEmitter(&probe.emitter);
    const info = try lookup(ctx, "openssl", test_client.client(), .{});
    defer info.destroy(ctx.allocator);
    try testing.expectEqual(@as(usize, 1), probe.seen);
}
