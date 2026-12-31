const std = @import("std");
const Context = @import("mere.zig").Context;
const sign = @import("sign.zig");
const errors = @import("errors.zig");
const path = @import("path.zig");

const Std = errors.StandardErrors;
pub const ManifestError = Std.OutOfMemory || Std.FileSystem || Std.PermissionDenied || Std.InvalidInput || error{SigningFailed};

pub const MAGIC: *const [8]u8 = "MEREMFST";
pub const SCHEMA_VERSION: u32 = 1;
pub const SCHEMA_VERSION_V2: u32 = 2;
pub const SCHEMA_VERSION_V3: u32 = 3;
pub const SCHEMA_VERSION_V4: u32 = 4;
pub const SCHEMA_VERSION_V5: u32 = 5;
pub const META_DIR = ".mere";
pub const MANIFEST_FILENAME = ".mere/manifest.v1";
pub const MANIFEST_SIG_FILENAME = ".mere/manifest.v1.sig";
pub const MANIFEST_V2_FILENAME = ".mere/manifest.v2";
pub const MANIFEST_V2_SIG_FILENAME = ".mere/manifest.v2.sig";
pub const MANIFEST_V3_FILENAME = ".mere/manifest.v3";
pub const MANIFEST_V3_SIG_FILENAME = ".mere/manifest.v3.sig";
pub const MANIFEST_V4_FILENAME = ".mere/manifest.v4";
pub const MANIFEST_V4_SIG_FILENAME = ".mere/manifest.v4.sig";
pub const MANIFEST_V5_FILENAME = ".mere/manifest.v5";
pub const MANIFEST_V5_SIG_FILENAME = ".mere/manifest.v5.sig";
pub const META_KDL_FILENAME = ".mere/meta.kdl";
pub const PROJECTION_FILENAME = ".mere/projection.v1";

pub const StoreHashFormat = enum {
    v1,
    v2,
    v3,
    v4,
};

pub const Format = enum {
    v1,
    v2,
    v3,
    v4,
    v5,

    pub fn manifestFilename(self: Format) []const u8 {
        return switch (self) {
            .v1 => MANIFEST_FILENAME,
            .v2 => MANIFEST_V2_FILENAME,
            .v3 => MANIFEST_V3_FILENAME,
            .v4 => MANIFEST_V4_FILENAME,
            .v5 => MANIFEST_V5_FILENAME,
        };
    }

    pub fn signatureFilename(self: Format) []const u8 {
        return switch (self) {
            .v1 => MANIFEST_SIG_FILENAME,
            .v2 => MANIFEST_V2_SIG_FILENAME,
            .v3 => MANIFEST_V3_SIG_FILENAME,
            .v4 => MANIFEST_V4_SIG_FILENAME,
            .v5 => MANIFEST_V5_SIG_FILENAME,
        };
    }

    pub fn schemaVersion(self: Format) u32 {
        return switch (self) {
            .v1 => SCHEMA_VERSION,
            .v2 => SCHEMA_VERSION_V2,
            .v3 => SCHEMA_VERSION_V3,
            .v4 => SCHEMA_VERSION_V4,
            .v5 => SCHEMA_VERSION_V5,
        };
    }

    pub fn signatureFormat(self: Format) sign.ManifestSignatureFormat {
        return switch (self) {
            .v1, .v2, .v3 => .legacy_raw,
            .v4, .v5 => .domain_v2,
        };
    }

    pub fn storeHashFormat(self: Format) StoreHashFormat {
        return switch (self) {
            .v1 => .v1,
            .v2 => .v2,
            .v3, .v4 => .v3,
            .v5 => .v4,
        };
    }
};

pub const formats_newest_first = [_]Format{ .v5, .v4, .v3, .v2, .v1 };

pub const PackageManifestV1 = struct {
    schema_version: u32,
    created_at: u64,
    release: u32,
    arch: []const u8,
    name: []const u8,
    version: []const u8,
    content_hash: [32]u8,

    pub fn encode(self: *const PackageManifestV1, allocator: std.mem.Allocator) ManifestError![]u8 {
        const total_size = 8 + // magic
            4 + // schema_version
            8 + // created_at
            4 + // release
            4 + self.arch.len + // arch_len + arch
            4 + self.name.len + // name_len + name
            4 + self.version.len + // version_len + version
            32; // content_hash

        var buffer = allocator.alloc(u8, total_size) catch {
            return ManifestError.OutOfMemory;
        };
        errdefer allocator.free(buffer);

        var offset: usize = 0;

        @memcpy(buffer[offset..][0..8], MAGIC);
        offset += 8;

        @memcpy(buffer[offset..][0..4], &std.mem.toBytes(self.schema_version));
        offset += 4;

        @memcpy(buffer[offset..][0..8], &std.mem.toBytes(self.created_at));
        offset += 8;

        @memcpy(buffer[offset..][0..4], &std.mem.toBytes(self.release));
        offset += 4;

        const arch_len: u32 = @intCast(self.arch.len);
        @memcpy(buffer[offset..][0..4], &std.mem.toBytes(arch_len));
        offset += 4;
        @memcpy(buffer[offset..][0..self.arch.len], self.arch);
        offset += self.arch.len;

        const name_len: u32 = @intCast(self.name.len);
        @memcpy(buffer[offset..][0..4], &std.mem.toBytes(name_len));
        offset += 4;
        @memcpy(buffer[offset..][0..self.name.len], self.name);
        offset += self.name.len;

        const version_len: u32 = @intCast(self.version.len);
        @memcpy(buffer[offset..][0..4], &std.mem.toBytes(version_len));
        offset += 4;
        @memcpy(buffer[offset..][0..self.version.len], self.version);
        offset += self.version.len;

        @memcpy(buffer[offset..][0..32], &self.content_hash);

        return buffer;
    }

    pub fn decode(data: []const u8) ManifestError!PackageManifestV1 {
        return decodeForSchema(data, SCHEMA_VERSION);
    }

    pub fn decodeV2(data: []const u8) ManifestError!PackageManifestV1 {
        return decodeForSchema(data, SCHEMA_VERSION_V2);
    }

    pub fn decodeForSchema(data: []const u8, expected_schema_version: u32) ManifestError!PackageManifestV1 {
        if (data.len < 8 + 4 + 8 + 4 + 4 + 4 + 4 + 32) {
            return ManifestError.InvalidInput;
        }

        var offset: usize = 0;

        if (!std.mem.eql(u8, data[offset..][0..8], MAGIC)) {
            return ManifestError.InvalidInput;
        }
        offset += 8;

        const schema_version = std.mem.readInt(u32, data[offset..][0..4], .little);
        if (schema_version != expected_schema_version) {
            return ManifestError.InvalidInput;
        }
        offset += 4;

        const created_at = std.mem.readInt(u64, data[offset..][0..8], .little);
        offset += 8;

        const release = std.mem.readInt(u32, data[offset..][0..4], .little);
        offset += 4;

        if (offset + 4 > data.len) return ManifestError.InvalidInput;
        const arch_len = std.mem.readInt(u32, data[offset..][0..4], .little);
        offset += 4;
        if (arch_len > 1024 or offset + arch_len > data.len) return ManifestError.InvalidInput;
        const arch = data[offset..][0..arch_len];
        offset += arch_len;

        if (offset + 4 > data.len) return ManifestError.InvalidInput;
        const name_len = std.mem.readInt(u32, data[offset..][0..4], .little);
        offset += 4;
        if (name_len > 1024 or offset + name_len > data.len) return ManifestError.InvalidInput;
        const name = data[offset..][0..name_len];
        offset += name_len;

        if (offset + 4 > data.len) return ManifestError.InvalidInput;
        const version_len = std.mem.readInt(u32, data[offset..][0..4], .little);
        offset += 4;
        if (version_len > 1024 or offset + version_len > data.len) return ManifestError.InvalidInput;
        const version = data[offset..][0..version_len];
        offset += version_len;

        if (offset + 32 > data.len) return ManifestError.InvalidInput;
        var content_hash: [32]u8 = undefined;
        @memcpy(&content_hash, data[offset..][0..32]);

        return PackageManifestV1{
            .schema_version = schema_version,
            .created_at = created_at,
            .release = release,
            .arch = arch,
            .name = name,
            .version = version,
            .content_hash = content_hash,
        };
    }

    pub fn contentHashHex(self: *const PackageManifestV1, allocator: std.mem.Allocator) ManifestError![]u8 {
        return allocator.print("{x}", .{self.content_hash}) catch {
            return ManifestError.OutOfMemory;
        };
    }
};

/// The format of the newest manifest in `dir_path`, or the oldest format when
/// it has none.
pub fn detectFormat(ctx: *Context, dir_path: []const u8) ManifestError!Format {
    for (formats_newest_first) |format| {
        const manifest_path = try std.fs.path.join(ctx.allocator, &.{ dir_path, format.manifestFilename() });
        defer ctx.allocator.free(manifest_path);
        std.Io.Dir.accessAbsolute(path.currentIo(), manifest_path, .{}) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return ctx.failFmt(switch (err) {
                error.AccessDenied, error.PermissionDenied => error.PermissionDenied,
                else => error.FileSystem,
            }, manifest_path, "failed to look for the package manifest ({s})", .{@errorName(err)}),
        };
        return format;
    }
    return .v1;
}

pub fn readManifestFile(ctx: *Context, dir_path: []const u8) ManifestError![]u8 {
    return readManifestFileForFormat(ctx, dir_path, .v1);
}

pub fn readManifestFileForFormat(ctx: *Context, dir_path: []const u8, format: Format) ManifestError![]u8 {
    const manifest_path = std.fs.path.join(ctx.allocator, &.{ dir_path, format.manifestFilename() }) catch {
        return ManifestError.OutOfMemory;
    };
    defer ctx.allocator.free(manifest_path);

    const io = path.currentIo();
    const file = path.openExistingFile(manifest_path) catch |err| return ctx.failFmt(@as(ManifestError, switch (err) {
        error.FileNotFound => ManifestError.InvalidInput,
        error.AccessDenied => ManifestError.PermissionDenied,
        else => ManifestError.FileSystem,
    }), manifest_path, "failed to open the package manifest ({s})", .{@errorName(err)});
    defer file.close(io);

    const stat = file.stat(io) catch |err| return ctx.failFmt(@as(ManifestError, switch (err) {
        error.AccessDenied => ManifestError.PermissionDenied,
        else => ManifestError.FileSystem,
    }), manifest_path, "failed to examine the package manifest ({s})", .{@errorName(err)});

    if (stat.size > 1024 * 1024) {
        return ctx.fail(ManifestError.InvalidInput, manifest_path, "the package manifest is too large");
    }

    const buffer = ctx.allocator.alloc(u8, @intCast(stat.size)) catch {
        return ManifestError.OutOfMemory;
    };
    errdefer ctx.allocator.free(buffer);

    const bytes_read = file.readPositionalAll(io, buffer, 0) catch |err| return ctx.failFmt(@as(ManifestError, switch (err) {
        error.AccessDenied => ManifestError.PermissionDenied,
        else => ManifestError.FileSystem,
    }), manifest_path, "failed to read the package manifest ({s})", .{@errorName(err)});

    if (bytes_read != stat.size) {
        return ctx.fail(ManifestError.FileSystem, manifest_path, "the package manifest changed while it was read");
    }

    return buffer;
}

pub fn writeManifest(ctx: *Context, dir_path: []const u8, manifest: *const PackageManifestV1, secret_key: []const u8) ManifestError!void {
    return writeManifestForFormat(ctx, dir_path, manifest, secret_key, .v1);
}

pub fn writeManifestV2(ctx: *Context, dir_path: []const u8, manifest: *const PackageManifestV1, secret_key: []const u8) ManifestError!void {
    return writeManifestForFormat(ctx, dir_path, manifest, secret_key, .v2);
}

pub fn writeManifestV3(ctx: *Context, dir_path: []const u8, manifest: *const PackageManifestV1, secret_key: []const u8) ManifestError!void {
    return writeManifestForFormat(ctx, dir_path, manifest, secret_key, .v3);
}

pub fn writeManifestV4(ctx: *Context, dir_path: []const u8, manifest: *const PackageManifestV1, secret_key: []const u8) ManifestError!void {
    return writeManifestForFormat(ctx, dir_path, manifest, secret_key, .v4);
}

pub fn writeManifestV5(ctx: *Context, dir_path: []const u8, manifest: *const PackageManifestV1, secret_key: []const u8) ManifestError!void {
    return writeManifestForFormat(ctx, dir_path, manifest, secret_key, .v5);
}

fn writeFailure(ctx: *Context, err: anyerror, file_path: []const u8, comptime step: []const u8) ManifestError {
    const failure: ManifestError = switch (err) {
        error.AccessDenied, error.PermissionDenied => error.PermissionDenied,
        else => error.FileSystem,
    };
    return ctx.failFmt(failure, file_path, "failed to " ++ step ++ " ({s})", .{@errorName(err)});
}

fn writeMetadataFile(ctx: *Context, file_path: []const u8, bytes: []const u8, comptime what: []const u8) ManifestError!void {
    const io = path.currentIo();
    var file = std.Io.Dir.createFileAbsolute(io, file_path, .{}) catch |err| return writeFailure(ctx, err, file_path, "create the " ++ what);
    defer file.close(io);
    file.writeStreamingAll(io, bytes) catch |err| return writeFailure(ctx, err, file_path, "write the " ++ what);
}

fn writeManifestForFormat(ctx: *Context, dir_path: []const u8, input: *const PackageManifestV1, secret_key: []const u8, format: Format) ManifestError!void {
    var manifest_copy = input.*;
    manifest_copy.schema_version = format.schemaVersion();
    const manifest = &manifest_copy;
    const manifest_bytes = try manifest.encode(ctx.allocator);
    defer ctx.allocator.free(manifest_bytes);

    const signature = sign.signManifestBytes(ctx.allocator, secret_key, manifest_bytes, format.signatureFormat()) catch |err| {
        if (err == error.OutOfMemory) return ManifestError.OutOfMemory;
        return ctx.failFmt(ManifestError.SigningFailed, dir_path, "failed to sign the package manifest ({s})", .{@errorName(err)});
    };
    defer ctx.allocator.free(signature);

    const meta_dir_path = std.fs.path.join(ctx.allocator, &.{ dir_path, META_DIR }) catch {
        return ManifestError.OutOfMemory;
    };
    defer ctx.allocator.free(meta_dir_path);
    path.ensureDirExists(meta_dir_path) catch |err| return writeFailure(ctx, err, meta_dir_path, "create the package metadata directory");

    const manifest_path = std.fs.path.join(ctx.allocator, &.{ dir_path, format.manifestFilename() }) catch {
        return ManifestError.OutOfMemory;
    };
    defer ctx.allocator.free(manifest_path);

    try writeMetadataFile(ctx, manifest_path, manifest_bytes, "package manifest");

    const sig_path = std.fs.path.join(ctx.allocator, &.{ dir_path, format.signatureFilename() }) catch {
        return ManifestError.OutOfMemory;
    };
    defer ctx.allocator.free(sig_path);

    try writeMetadataFile(ctx, sig_path, signature, "package manifest signature");
}

// Tests

// Spec #17: Manifest encode/decode round-trip
test "PackageManifestV1 encode/decode roundtrip" {
    const allocator = std.testing.allocator;

    const original = PackageManifestV1{
        .schema_version = 1,
        .created_at = 1706745600,
        .release = 3,
        .arch = "x86_64",
        .name = "test-package",
        .version = "1.2.3",
        .content_hash = @as([32]u8, @splat(0xaa)),
    };

    const encoded = try original.encode(allocator);
    defer allocator.free(encoded);

    const decoded = try PackageManifestV1.decode(encoded);

    try std.testing.expectEqual(@as(u32, 1), decoded.schema_version);
    try std.testing.expectEqual(@as(u64, 1706745600), decoded.created_at);
    try std.testing.expectEqual(@as(u32, 3), decoded.release);
    try std.testing.expectEqualStrings("x86_64", decoded.arch);
    try std.testing.expectEqualStrings("test-package", decoded.name);
    try std.testing.expectEqualStrings("1.2.3", decoded.version);
    try std.testing.expectEqualSlices(u8, &(@as([32]u8, @splat(0xaa))), &decoded.content_hash);
}

// Spec #17: Magic is "MEREMFST"
test "PackageManifestV1 decode rejects invalid magic" {
    var data: [100]u8 = undefined;
    @memset(&data, 0);
    @memcpy(data[0..8], "BADMAGIC");

    try std.testing.expectError(ManifestError.InvalidInput, PackageManifestV1.decode(&data));
}

// Spec #17: Unknown schema_version rejected
test "PackageManifestV1 decode rejects unknown schema version" {
    const allocator = std.testing.allocator;

    var manifest = PackageManifestV1{
        .schema_version = 99,
        .created_at = 1706745600,
        .release = 1,
        .arch = "x86_64",
        .name = "test",
        .version = "1.0",
        .content_hash = @as([32]u8, @splat(0)),
    };

    // Manually encode with wrong schema version
    const encoded = try manifest.encode(allocator);
    defer allocator.free(encoded);

    // The encoded data has schema_version=99, which should be rejected
    try std.testing.expectError(ManifestError.InvalidInput, PackageManifestV1.decode(encoded));
}

// Spec #17: Truncated data rejected
test "PackageManifestV1 decode rejects truncated data" {
    const data = "MEREMFST" ++ @as([10]u8, @splat(0)); // Too short
    try std.testing.expectError(ManifestError.InvalidInput, PackageManifestV1.decode(data));
}

// Spec #17: contentHashHex is 64 hex chars
test "PackageManifestV1 contentHashHex produces 64 hex chars" {
    const allocator = std.testing.allocator;

    const manifest = PackageManifestV1{
        .schema_version = 1,
        .created_at = 0,
        .release = 1,
        .arch = "any",
        .name = "test",
        .version = "1.0",
        .content_hash = [_]u8{ 0x01, 0x23, 0x45, 0x67, 0x89, 0xab, 0xcd, 0xef } ++ @as([24]u8, @splat(0)),
    };

    const hex = try manifest.contentHashHex(allocator);
    defer allocator.free(hex);

    try std.testing.expectEqual(@as(usize, 64), hex.len);
    try std.testing.expect(std.mem.startsWith(u8, hex, "0123456789abcdef"));
}

// Spec #17: Total size matches formula
test "PackageManifestV1 encoded size matches formula" {
    const allocator = std.testing.allocator;

    const manifest = PackageManifestV1{
        .schema_version = 1,
        .created_at = 1706745600,
        .release = 5,
        .arch = "x86_64",
        .name = "example-package",
        .version = "2.1.0",
        .content_hash = @as([32]u8, @splat(0xbb)),
    };

    const encoded = try manifest.encode(allocator);
    defer allocator.free(encoded);

    // Formula: 8 + 4 + 8 + 4 + 4 + arch.len + 4 + name.len + 4 + version.len + 32
    const expected_size = 8 + // magic
        4 + // schema_version
        8 + // created_at
        4 + // release
        4 + manifest.arch.len + // arch_len + arch
        4 + manifest.name.len + // name_len + name
        4 + manifest.version.len + // version_len + version
        32; // content_hash

    try std.testing.expectEqual(expected_size, encoded.len);
}

test "writeManifest maps makePath AccessDenied to PermissionDenied" {
    if (std.os.linux.geteuid() == 0) return error.SkipZigTest;

    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const allocator = test_env.ctx.allocator;
    const key_pair = try sign.generateKeyPair();
    defer {
        var sk = key_pair.secret_key;
        sk.deinit();
    }

    const locked_parent = try std.fs.path.join(allocator, &.{ test_env.path, "locked-parent" });
    defer allocator.free(locked_parent);
    try path.ensureDirExists(locked_parent);
    {
        var locked_parent_dir = try path.openExistingDir(locked_parent);
        defer locked_parent_dir.close(path.currentIo());
        try locked_parent_dir.setPermissions(path.currentIo(), .fromMode(0o555));
    }
    defer {
        if (path.openExistingDir(locked_parent)) |locked_parent_dir| {
            var dir_handle = locked_parent_dir;
            defer dir_handle.close(path.currentIo());
            dir_handle.setPermissions(path.currentIo(), .fromMode(0o755)) catch {};
        } else |_| {}
    }

    const target_dir = try std.fs.path.join(allocator, &.{ locked_parent, "pkg-root" });
    defer allocator.free(target_dir);

    const manifest = PackageManifestV1{
        .schema_version = SCHEMA_VERSION,
        .created_at = 1700000000,
        .release = 1,
        .arch = "x86_64",
        .name = "pkg",
        .version = "1.0.0",
        .content_hash = @as([32]u8, @splat(0x42)),
    };

    try std.testing.expectError(
        ManifestError.PermissionDenied,
        writeManifest(&test_env.ctx, target_dir, &manifest, key_pair.secret_key.key[0..]),
    );
}

test "readManifestFile reports InvalidInput when manifest is missing" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const package_dir = try std.fs.path.join(test_env.ctx.allocator, &.{ test_env.path, "pkg-missing-manifest" });
    defer test_env.ctx.allocator.free(package_dir);
    try path.ensureDirExists(package_dir);

    try std.testing.expectError(ManifestError.InvalidInput, readManifestFile(&test_env.ctx, package_dir));
}

test "manifest formats separate signature and store hash identities" {
    try std.testing.expectEqual(@as(u32, 4), Format.v4.schemaVersion());
    try std.testing.expectEqualStrings(MANIFEST_V4_FILENAME, Format.v4.manifestFilename());
    try std.testing.expectEqualStrings(MANIFEST_V4_SIG_FILENAME, Format.v4.signatureFilename());
    try std.testing.expectEqual(sign.ManifestSignatureFormat.domain_v2, Format.v4.signatureFormat());
    try std.testing.expectEqual(sign.ManifestSignatureFormat.legacy_raw, Format.v3.signatureFormat());
    try std.testing.expectEqual(StoreHashFormat.v3, Format.v4.storeHashFormat());

    try std.testing.expectEqual(@as(u32, 5), Format.v5.schemaVersion());
    try std.testing.expectEqualStrings(MANIFEST_V5_FILENAME, Format.v5.manifestFilename());
    try std.testing.expectEqualStrings(MANIFEST_V5_SIG_FILENAME, Format.v5.signatureFilename());
    try std.testing.expectEqual(sign.ManifestSignatureFormat.domain_v2, Format.v5.signatureFormat());
    try std.testing.expectEqual(StoreHashFormat.v4, Format.v5.storeHashFormat());
}

test "detectFormat selects the newest manifest without fallback" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const package_dir = try std.fs.path.join(test_env.ctx.allocator, &.{ test_env.path, "pkg" });
    defer test_env.ctx.allocator.free(package_dir);
    const meta_dir = try std.fs.path.join(test_env.ctx.allocator, &.{ package_dir, META_DIR });
    defer test_env.ctx.allocator.free(meta_dir);
    try path.ensureDirExists(meta_dir);

    const v4_path = try std.fs.path.join(test_env.ctx.allocator, &.{ package_dir, MANIFEST_V4_FILENAME });
    defer test_env.ctx.allocator.free(v4_path);
    var v4_file = try std.Io.Dir.createFileAbsolute(path.currentIo(), v4_path, .{});
    v4_file.close(path.currentIo());
    try std.testing.expectEqual(Format.v4, try detectFormat(&test_env.ctx, package_dir));

    const v5_path = try std.fs.path.join(test_env.ctx.allocator, &.{ package_dir, MANIFEST_V5_FILENAME });
    defer test_env.ctx.allocator.free(v5_path);
    var v5_file = try std.Io.Dir.createFileAbsolute(path.currentIo(), v5_path, .{});
    v5_file.close(path.currentIo());
    try std.testing.expectEqual(Format.v5, try detectFormat(&test_env.ctx, package_dir));

    // One that cannot be looked for is not taken for an older format.
    try test_env.tmp.dir.createDirPath(path.currentIo(), "loop");
    try test_env.tmp.dir.symLink(path.currentIo(), ".mere", "loop/.mere", .{});
    const loop_dir = try std.fs.path.join(test_env.ctx.allocator, &.{ test_env.path, "loop" });
    defer test_env.ctx.allocator.free(loop_dir);
    try std.testing.expectError(error.FileSystem, detectFormat(&test_env.ctx, loop_dir));
    try @import("errors.zig").expectExplained(&test_env.ctx, error.FileSystem, .{ .subject = "loop/.mere/manifest.v5", .details = "SymLinkLoop" });
}

test "a manifest signature that cannot be written names the file" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }
    const ctx = &test_env.ctx;
    try test_env.tmp.dir.createDirPath(path.currentIo(), MANIFEST_SIG_FILENAME);
    const key_pair = try sign.generateKeyPair();
    const pkg_manifest = PackageManifestV1{
        .schema_version = 1,
        .created_at = 1706745600,
        .name = "signed",
        .version = "1.0.0",
        .release = 1,
        .arch = "x86_64",
        .content_hash = @as([32]u8, @splat(0xAB)),
    };
    try std.testing.expectError(ManifestError.FileSystem, writeManifest(ctx, test_env.path, &pkg_manifest, &key_pair.secret_key.key));
    try @import("errors.zig").expectExplained(ctx, error.FileSystem, .{ .subject = MANIFEST_SIG_FILENAME, .details = "failed to create the package manifest signature (IsDir)" });
}
