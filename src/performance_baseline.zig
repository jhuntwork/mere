const std = @import("std");
const activation = @import("activation.zig");
const archive = @import("archive.zig");
const Context = @import("mere.zig").Context;
const config = @import("config.zig");
const download = @import("download.zig");
const generation = @import("generation.zig");
const hash = @import("hash.zig");
const import_mod = @import("import.zig");
const install = @import("install.zig");
const manifest = @import("manifest.zig");
const path = @import("path.zig");
const profile = @import("profile.zig");
const projection_index = @import("projection_index.zig");
const sign = @import("sign.zig");
const store = @import("store.zig");
const test_helpers = @import("test_helpers.zig");

const package_count = 8;
const files_per_package = 24;
const default_bytes_per_file = 1024;
const max_bytes_per_file = 64 * 1024 * 1024;
const cold_install_samples = 5;
const warm_install_samples = 9;
const existing_object_samples = 5;
const generation_samples = 7;
const activation_samples = 11;

/// About the size of a desktop system profile: 33,000 entries.
const profile_package_count = 120;
const profile_files_per_package = 275;
const profile_files_per_dir = 25;
const profile_samples = 7;

fn monotonicNs() i128 {
    return std.Io.Clock.Timestamp.now(path.currentIo(), .awake).raw.toNanoseconds();
}

fn elapsedNs(started_at: i128) u64 {
    return @intCast(monotonicNs() - started_at);
}

fn median(values: []u64) u64 {
    std.mem.sort(u64, values, {}, std.sort.asc(u64));
    return values[values.len / 2];
}

/// Payload bytes per fixture file. MERE_BENCH_BYTES_PER_FILE overrides the
/// default so content-hashing cost can be measured at realistic package sizes.
fn bytesPerFile() !usize {
    const raw = std.c.getenv("MERE_BENCH_BYTES_PER_FILE") orelse return default_bytes_per_file;
    const value = try std.fmt.parseInt(usize, std.mem.span(raw), 10);
    if (value == 0 or value > max_bytes_per_file) return error.InvalidBenchmarkPayloadSize;
    return value;
}

fn printResult(name: []const u8, samples: []u64) void {
    const value_ns = median(samples);
    std.debug.print("{s}\t{d}\t{d}\n", .{ name, samples.len, value_ns / std.time.ns_per_us });
}

fn createBenchmarkPackage(ctx: anytype, fixture_root: []const u8, package_index: usize, bytes_per_file: usize) ![]const u8 {
    const name = try ctx.allocator.print("bench-{d:0>2}", .{package_index});
    errdefer ctx.allocator.free(name);

    const staging = try std.fs.path.join(ctx.allocator, &.{ fixture_root, "package-staging", name });
    defer ctx.allocator.free(staging);
    try path.ensureDirExists(staging);

    const payload_dir = try std.fs.path.join(ctx.allocator, &.{ staging, "usr", "share", "mere-benchmark", name });
    defer ctx.allocator.free(payload_dir);
    try path.ensureDirExists(payload_dir);

    const payload = try ctx.allocator.alloc(u8, bytes_per_file);
    defer ctx.allocator.free(payload);
    @memset(payload, @intCast('a' + package_index % 26));
    for (0..files_per_package) |file_index| {
        const file_path = try ctx.allocator.print("{s}/file-{d:0>3}", .{ payload_dir, file_index });
        defer ctx.allocator.free(file_path);
        var file = try path.makePathAndOpenFile(file_path);
        try file.writeStreamingAll(path.currentIo(), payload);
        file.close(path.currentIo());
    }

    const content_hash = try hash.calculateStoreContentHash(ctx.allocator, staging, null);
    defer ctx.allocator.free(content_hash);
    var content_hash_bytes: [32]u8 = undefined;
    _ = try std.fmt.hexToBytes(&content_hash_bytes, content_hash);

    const metadata_dir = try std.fs.path.join(ctx.allocator, &.{ staging, manifest.META_DIR });
    defer ctx.allocator.free(metadata_dir);
    try path.ensureDirExists(metadata_dir);

    const secret_key_path = try std.fs.path.join(ctx.allocator, &.{ fixture_root, ".mere", "keys", "mere.key" });
    defer ctx.allocator.free(secret_key_path);
    const secret_key = try sign.SecretKey.loadFromFile(ctx, secret_key_path);
    const package_manifest = manifest.PackageManifestV1{
        .schema_version = 1,
        .created_at = 1706745600,
        .release = 1,
        .arch = test_helpers.host_arch,
        .name = name,
        .version = "1.0.0",
        .content_hash = content_hash_bytes,
    };
    try manifest.writeManifest(ctx, staging, &package_manifest, &secret_key.key);

    var projection = try projection_index.deriveFromPayload(ctx.allocator, staging);
    defer projection.deinit();
    try projection_index.writeFile(ctx.allocator, staging, &projection);

    const archive_path = try ctx.allocator.print("{s}/archives/{s}.mpk", .{ fixture_root, name });
    defer ctx.allocator.free(archive_path);
    const archive_dir = std.fs.path.dirname(archive_path).?;
    try path.ensureDirExists(archive_dir);
    try archive.createPackageArchive(ctx, staging, archive_path);

    ctx.signing_key_path = secret_key_path;
    const one = [_][]const u8{archive_path};
    try import_mod.packages(ctx, "benchmark", one[0..], false);
    return name;
}

fn resetInstallState(ctx: anytype, fixture_root: []const u8) !void {
    try resetLeaves(ctx, fixture_root, &.{ "store", "profiles", "cache", "gc-roots" });
}

/// Remove profile and GC-root state but keep the store and archive cache, so
/// the next install finds every store object already present and must admit
/// it as an existing object.
fn resetProfileState(ctx: anytype, fixture_root: []const u8) !void {
    try resetLeaves(ctx, fixture_root, &.{ "profiles", "gc-roots" });
}

fn resetLeaves(ctx: anytype, fixture_root: []const u8, leaves: []const []const u8) !void {
    const allocator = ctx.allocator;
    for (leaves) |leaf| {
        const target = try std.fs.path.join(allocator, &.{ fixture_root, "mere", leaf });
        defer allocator.free(target);
        _ = store.clearImmutable(ctx, target);
        store.makeTreeWritable(ctx, target);
        path.deleteTreeAbsolute(target) catch |err| {
            if (err != error.FileNotFound) return err;
        };
    }
}

/// Write a store object holding only a projection index, which is all that
/// building a profile reads from a package without realizers.
fn createProfileScalePackage(ctx: anytype, store_root: []const u8, index: usize, version: []const u8) !generation.PackageEntry {
    const allocator = ctx.allocator;
    const name = try allocator.print("scale-{d:0>3}", .{index});
    errdefer allocator.free(name);
    const content_hash = try allocator.print("{x:0>62}{s:0>2}", .{ index, version });
    errdefer allocator.free(content_hash);
    const store_path = try allocator.print("{s}/{s}-{s}-{s}", .{ store_root, content_hash, name, version });
    errdefer allocator.free(store_path);

    var projection = projection_index.Data.init(allocator);
    defer projection.deinit();
    for (0..profile_files_per_package) |file_index| {
        const file_path = try allocator.print("usr/share/{s}/dir-{d:0>2}/file-{d:0>3}", .{
            name,
            file_index / profile_files_per_dir,
            file_index,
        });
        defer allocator.free(file_path);
        try projection.addPath(file_path);
    }
    try projection.canonicalize();
    try path.ensureDirExists(store_path);
    try projection_index.writeFile(allocator, store_path, &projection);

    return .{
        .name = name,
        .version = version,
        .release = 1,
        .arch = test_helpers.host_arch,
        .store_path = store_path,
        .content_hash = content_hash,
    };
}

fn freeProfileScalePackage(ctx: anytype, entry: generation.PackageEntry) void {
    ctx.allocator.free(entry.name);
    ctx.allocator.free(entry.store_path);
    ctx.allocator.free(entry.content_hash);
}

const ProfileScaleTimes = struct {
    first: [profile_samples]u64,
    upgrade: [profile_samples]u64,
};

/// Build generations of a profile the size of a real system: from nothing,
/// and from a parent that differs in one package.
fn measureProfileScale(ctx: anytype, fixture_root: []const u8) !ProfileScaleTimes {
    const allocator = ctx.allocator;
    const store_root = try std.fs.path.join(allocator, &.{ fixture_root, "mere", "store" });
    defer allocator.free(store_root);

    var packages: [profile_package_count]generation.PackageEntry = undefined;
    var created: usize = 0;
    defer for (packages[0..created]) |entry| freeProfileScalePackage(ctx, entry);
    for (&packages, 0..) |*entry, index| {
        entry.* = try createProfileScalePackage(ctx, store_root, index, "1");
        created += 1;
    }
    const other_version = try createProfileScalePackage(ctx, store_root, 0, "2");
    defer freeProfileScalePackage(ctx, other_version);
    var upgraded = packages;
    upgraded[0] = other_version;

    const profile_dir = try std.fs.path.join(allocator, &.{ fixture_root, "mere", "profiles", "scale-benchmark" });
    defer allocator.free(profile_dir);
    try path.ensureDirExists(profile_dir);

    var times: ProfileScaleTimes = undefined;
    var parent: u32 = 0;
    for (&times.first) |*sample| {
        const started_at = monotonicNs();
        parent = try profile.createGeneration(ctx, profile_dir, store_root, &packages, null);
        sample.* = elapsedNs(started_at);
    }
    for (&times.upgrade, 0..) |*sample, index| {
        const selection = if (index % 2 == 0) &upgraded else &packages;
        const started_at = monotonicNs();
        parent = try profile.createGeneration(ctx, profile_dir, store_root, selection, parent);
        sample.* = elapsedNs(started_at);
    }
    return times;
}

test "install and activation performance baseline" {
    var test_env = try test_helpers.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }
    const ctx = &test_env.ctx;

    const bytes_per_file = try bytesPerFile();
    var package_names: [package_count][]const u8 = undefined;
    for (0..package_count) |index| {
        package_names[index] = try createBenchmarkPackage(ctx, test_env.path, index, bytes_per_file);
    }
    defer for (package_names) |name| ctx.allocator.free(name);

    ctx.configuration = config.Config.init(ctx, ctx.allocator);
    defer {
        if (ctx.configuration) |*cfg| cfg.deinit();
        ctx.configuration = null;
    }

    var http_client = try download.HttpTransferClient.init(ctx, "mere-performance-baseline");
    defer download.HttpTransferClient.cleanupFn(ctx, http_client);
    const client = http_client.client();

    var cold_times: [cold_install_samples]u64 = undefined;
    for (&cold_times) |*sample| {
        try resetInstallState(ctx, test_env.path);
        ctx.resetDiagnostics();
        const started_at = monotonicNs();
        _ = try install.installPackagesFromConfig(ctx, &package_names, client, "benchmark", .{});
        sample.* = elapsedNs(started_at);
    }

    var warm_times: [warm_install_samples]u64 = undefined;
    for (&warm_times) |*sample| {
        ctx.resetDiagnostics();
        const started_at = monotonicNs();
        _ = try install.installPackagesFromConfig(ctx, &package_names, client, "benchmark", .{});
        sample.* = elapsedNs(started_at);
    }

    // Existing-object admission: the store and archive cache are intact but no
    // profile references the objects, so each one goes through existing-object
    // admission (content verification, and hardening when privileged).
    var existing_object_times: [existing_object_samples]u64 = undefined;
    for (&existing_object_times) |*sample| {
        try resetProfileState(ctx, test_env.path);
        ctx.resetDiagnostics();
        const started_at = monotonicNs();
        _ = try install.installPackagesFromConfig(ctx, &package_names, client, "benchmark", .{});
        sample.* = elapsedNs(started_at);
    }

    const store_root = try std.fs.path.join(ctx.allocator, &.{ test_env.path, "mere", "store" });
    defer ctx.allocator.free(store_root);
    const named_profile_dir = try std.fs.path.join(ctx.allocator, &.{ test_env.path, "mere", "profiles", "benchmark" });
    defer ctx.allocator.free(named_profile_dir);
    const named_root = try profile.getRootPath(ctx.allocator, named_profile_dir);
    defer ctx.allocator.free(named_root);
    var installed_manifest = try generation.readManifest(ctx.allocator, store_root, named_root);
    defer installed_manifest.deinit();

    const generation_profile_dir = try std.fs.path.join(ctx.allocator, &.{ test_env.path, "mere", "profiles", "generation-benchmark" });
    defer ctx.allocator.free(generation_profile_dir);
    try path.ensureDirExists(generation_profile_dir);

    var generation_times: [generation_samples]u64 = undefined;
    var generation_numbers: [generation_samples]u32 = undefined;
    var parent: ?u32 = null;
    for (&generation_times, &generation_numbers) |*sample, *number| {
        const started_at = monotonicNs();
        number.* = try profile.createGeneration(ctx, generation_profile_dir, store_root, installed_manifest.packages.items, parent);
        sample.* = elapsedNs(started_at);
        parent = number.*;
    }

    // Generation construction does not require privilege, but constructing a
    // profile literally named "system" enforces root-owned store objects.
    // Build under a neutral name, then publish the completed synthetic fixture
    // at the system path used by the activation API.
    const system_profile_dir = try std.fs.path.join(ctx.allocator, &.{ test_env.path, "mere", "profiles", "system" });
    defer ctx.allocator.free(system_profile_dir);
    try std.Io.Dir.renameAbsolute(generation_profile_dir, system_profile_dir, path.currentIo());

    var fast_activation_times: [activation_samples]u64 = undefined;
    for (&fast_activation_times, 0..) |*sample, index| {
        const generation_number = generation_numbers[index % generation_numbers.len];
        const started_at = monotonicNs();
        const activation_result = activation.activateSystemGeneration(ctx, generation_number, .fast);
        try std.testing.expectEqual(activation.ActivationOutcome.committed, activation_result.outcome);
        sample.* = elapsedNs(started_at);
    }

    var full_activation_times: [activation_samples]u64 = undefined;
    for (&full_activation_times, 0..) |*sample, index| {
        const generation_number = generation_numbers[index % generation_numbers.len];
        const started_at = monotonicNs();
        const activation_result = activation.activateSystemGeneration(ctx, generation_number, .full_store);
        try std.testing.expectEqual(activation.ActivationOutcome.committed, activation_result.outcome);
        sample.* = elapsedNs(started_at);
    }

    // The test allocator checks every allocation, which would swamp the
    // in-memory planning this measures. The CLI links libc and gets this one.
    var profile_ctx = Context.init(std.heap.c_allocator, test_env.path);
    defer profile_ctx.deinit();
    var profile_times = try measureProfileScale(&profile_ctx, test_env.path);

    std.debug.print(
        "\nMere install/activation performance baseline\n" ++
            "fixture\tpackages={d}\tfiles_per_package={d}\tbytes_per_file={d}\tprivileged={}\n" ++
            "scenario\tsamples\tmedian_us\n",
        .{ package_count, files_per_package, bytes_per_file, store.isPrivileged() },
    );
    printResult("cold_local_install", &cold_times);
    printResult("warm_noop_install", &warm_times);
    printResult("existing_object_install", &existing_object_times);
    printResult("incremental_generation", &generation_times);
    printResult("fast_activation", &fast_activation_times);
    printResult("full_store_activation", &full_activation_times);
    std.debug.print(
        "profile fixture\tpackages={d}\tentries={d}\n",
        .{ profile_package_count, profile_package_count * profile_files_per_package },
    );
    printResult("profile_first_generation", &profile_times.first);
    printResult("profile_one_package_upgrade", &profile_times.upgrade);
}
