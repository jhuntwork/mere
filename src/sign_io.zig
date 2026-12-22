const std = @import("std");
const mere = @import("mere.zig");
const fault_injection = @import("fault_injection.zig");
const sign_crypto = @import("sign_crypto.zig");
const path = @import("path.zig");
const errors = @import("errors.zig");

const Std = errors.StandardErrors;
pub const SignIOError = Std.OutOfMemory || Std.FileSystem || Std.PermissionDenied || Std.InvalidInput || error{
    FileAlreadyExists,
    InvalidSize,
};

const key_magic = [8]u8{ 'M', 'E', 'R', 'E', 'K', 'E', 'Y', 0 };
const key_version: u8 = 1;
const key_algorithm_ed25519: u8 = 1;

const KeyKind = enum(u8) {
    public = 1,
    secret = 2,
};

const key_header_size = 16;
pub const public_key_file_size: u64 = key_header_size + sign_crypto.public_key_len;

fn mapOpenOrCreateError(err: anyerror) SignIOError {
    return switch (err) {
        error.AccessDenied, error.PermissionDenied => SignIOError.PermissionDenied,
        error.OutOfMemory => SignIOError.OutOfMemory,
        error.NameTooLong, error.InvalidUtf8, error.BadPathName => SignIOError.InvalidInput,
        else => SignIOError.FileSystem,
    };
}

fn mapReadOrWriteError(err: anyerror) SignIOError {
    return switch (err) {
        error.AccessDenied, error.PermissionDenied => SignIOError.PermissionDenied,
        else => SignIOError.FileSystem,
    };
}

fn readFixedSizeFile(comptime N: usize, file_path: []const u8) SignIOError![N]u8 {
    const io = path.currentIo();
    const file = path.openExistingFile(file_path) catch |err| {
        return mapOpenOrCreateError(err);
    };
    defer file.close(io);
    var data: [N]u8 = undefined;
    const n = file.readPositionalAll(io, &data, 0) catch |err| return mapReadOrWriteError(err);
    if (n != N) return SignIOError.InvalidSize;
    var extra: [1]u8 = undefined;
    const extra_n = file.readPositionalAll(io, &extra, N) catch |err| return mapReadOrWriteError(err);
    if (extra_n != 0) return SignIOError.InvalidSize;
    return data;
}

fn readKeyFile(
    comptime kind: KeyKind,
    comptime N: usize,
    file_path: []const u8,
) SignIOError![N]u8 {
    const io = path.currentIo();
    const file = path.openExistingFile(file_path) catch |err| {
        return mapOpenOrCreateError(err);
    };
    defer file.close(io);

    var header: [key_header_size]u8 = undefined;
    const header_n = file.readPositionalAll(io, &header, 0) catch |err| return mapReadOrWriteError(err);
    if (header_n != header.len) return SignIOError.InvalidSize;
    if (!std.mem.eql(u8, header[0..key_magic.len], key_magic[0..])) return SignIOError.InvalidSize;
    if (header[8] != key_version) return SignIOError.InvalidSize;
    if (header[9] != @backingInt(kind)) return SignIOError.InvalidSize;
    if (header[10] != key_algorithm_ed25519) return SignIOError.InvalidSize;

    const payload_len = std.mem.readInt(u32, header[12..16], .little);
    if (payload_len != N) return SignIOError.InvalidSize;

    var data: [N]u8 = undefined;
    const n = file.readPositionalAll(io, &data, key_header_size) catch |err| return mapReadOrWriteError(err);
    if (n != N) return SignIOError.InvalidSize;

    var extra: [1]u8 = undefined;
    const extra_n = file.readPositionalAll(io, &extra, key_header_size + N) catch |err| return mapReadOrWriteError(err);
    if (extra_n != 0) return SignIOError.InvalidSize;
    return data;
}

/// Remove a key file this process created but could not finish or publish.
fn removeKeyFile(ctx: *mere.Context, file_path: []const u8) void {
    const io = path.currentIo();
    ctx.ignore(if (std.fs.path.isAbsolute(file_path))
        std.Io.Dir.deleteFileAbsolute(io, file_path)
    else
        std.Io.Dir.cwd().deleteFile(io, file_path), "removing an unfinished key file");
}

/// Create `file_path`, which must not exist, and write a key to it. A file
/// that cannot be written completely is removed, so it is neither taken for
/// a key nor in the way of another attempt.
fn writeKeyFile(
    ctx: *mere.Context,
    comptime kind: KeyKind,
    file_path: []const u8,
    data: []const u8,
    permissions: std.Io.File.Permissions,
) SignIOError!void {
    const io = path.currentIo();
    var header: [key_header_size]u8 = undefined;
    @memcpy(header[0..key_magic.len], key_magic[0..]);
    header[8] = key_version;
    header[9] = @backingInt(kind);
    header[10] = key_algorithm_ed25519;
    header[11] = 0;
    std.mem.writeInt(u32, header[12..16], @intCast(data.len), .little);

    // Exclusive, so the cleanup below only ever removes this call's own file.
    const create_flags: std.Io.Dir.CreateFileOptions = .{ .exclusive = true, .permissions = permissions };
    const out = if (std.fs.path.isAbsolute(file_path))
        std.Io.Dir.createFileAbsolute(io, file_path, create_flags) catch |err| return mapOpenOrCreateError(err)
    else
        std.Io.Dir.cwd().createFile(io, file_path, create_flags) catch |err| return mapOpenOrCreateError(err);
    defer out.close(io);
    errdefer removeKeyFile(ctx, file_path);

    out.writeStreamingAll(io, &header) catch |err| return mapReadOrWriteError(err);
    fault_injection.hit(.key_file_partly_written) catch |err| return mapReadOrWriteError(err);
    out.writeStreamingAll(io, data) catch |err| return mapReadOrWriteError(err);
}

pub fn readPublicKeyFile(file_path: []const u8) SignIOError![sign_crypto.public_key_len]u8 {
    return readKeyFile(.public, sign_crypto.public_key_len, file_path);
}

pub fn readSecretKeyFile(file_path: []const u8) SignIOError![sign_crypto.secret_key_len]u8 {
    return readKeyFile(.secret, sign_crypto.secret_key_len, file_path);
}

pub fn readSignatureFile(file_path: []const u8) SignIOError![sign_crypto.signature_len]u8 {
    return readFixedSizeFile(sign_crypto.signature_len, file_path);
}

pub fn readRawFile(file_path: []const u8) SignIOError![]u8 {
    const io = path.currentIo();
    const file = path.openExistingFile(file_path) catch |err| {
        return mapOpenOrCreateError(err);
    };
    defer file.close(io);

    const stat = file.stat(io) catch |err| return mapReadOrWriteError(err);
    const size = stat.size;
    if (size > 1024 * 1024) return SignIOError.InvalidSize;

    const buffer = std.heap.page_allocator.alloc(u8, size) catch return SignIOError.OutOfMemory;
    errdefer std.heap.page_allocator.free(buffer);

    const n = file.readPositionalAll(io, buffer, 0) catch |err| return mapReadOrWriteError(err);
    if (n != size) return SignIOError.FileSystem;

    return buffer;
}

pub fn writeSignatureFileRaw(file_path: []const u8, data: []const u8) SignIOError!void {
    if (data.len != sign_crypto.signature_len) return SignIOError.InvalidSize;
    const io = path.currentIo();
    path.ensureParent(file_path) catch |err| return mapOpenOrCreateError(err);
    const out = if (std.fs.path.isAbsolute(file_path))
        std.Io.Dir.createFileAbsolute(io, file_path, .{ .truncate = true }) catch |err| return mapOpenOrCreateError(err)
    else
        std.Io.Dir.cwd().createFile(io, file_path, .{ .truncate = true }) catch |err| return mapOpenOrCreateError(err);
    defer out.close(io);
    out.writeStreamingAll(io, data) catch |err| return mapReadOrWriteError(err);
    return;
}

pub fn writePublicKeyFile(ctx: *mere.Context, file_path: []const u8, data: []const u8) SignIOError!void {
    if (data.len != sign_crypto.public_key_len) return SignIOError.InvalidSize;
    if (path.fileExists(file_path)) return SignIOError.FileAlreadyExists;
    path.ensureParent(file_path) catch |err| return mapOpenOrCreateError(err);
    return writeKeyFile(ctx, .public, file_path, data, .default_file);
}

pub fn writeSecretKeyFile(ctx: *mere.Context, file_path: []const u8, data: []const u8) SignIOError!void {
    if (data.len != sign_crypto.secret_key_len) return SignIOError.InvalidSize;
    if (path.fileExists(file_path)) return SignIOError.FileAlreadyExists;
    path.ensureParent(file_path) catch |err| return mapOpenOrCreateError(err);

    const dirname = std.fs.path.dirname(file_path) orelse ".";
    const basename = std.fs.path.basename(file_path);
    const tmp_name = std.heap.page_allocator.print(".{s}.tmp", .{basename}) catch return SignIOError.OutOfMemory;
    defer std.heap.page_allocator.free(tmp_name);

    const tmp_path = std.fs.path.join(std.heap.page_allocator, &.{ dirname, tmp_name }) catch return SignIOError.OutOfMemory;
    defer std.heap.page_allocator.free(tmp_path);

    try writeKeyFile(ctx, .secret, tmp_path, data, .fromMode(0o600));
    errdefer removeKeyFile(ctx, tmp_path);

    const io = path.currentIo();
    if (std.fs.path.isAbsolute(file_path)) {
        std.Io.Dir.renameAbsolute(tmp_path, file_path, io) catch |err| return mapOpenOrCreateError(err);
    } else {
        std.Io.Dir.cwd().rename(tmp_path, std.Io.Dir.cwd(), file_path, io) catch |err| return mapOpenOrCreateError(err);
    }
    return;
}

test "sign_io: writeSignatureFileRaw and readSignatureFile roundtrip" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(path.currentIo(), &buf);
    const dir = buf[0..dir_len];

    const sig_path = try std.fs.path.join(testing.allocator, &.{ dir, "test.sig" });
    defer testing.allocator.free(sig_path);

    // Prepare signature-sized data
    var data: [sign_crypto.signature_len]u8 = undefined;
    var i: usize = 0;
    while (i < data.len) : (i += 1) {
        data[i] = 0xAA;
    }

    try writeSignatureFileRaw(sig_path, data[0..]);

    const read_sig = try readSignatureFile(sig_path);
    try testing.expectEqualSlices(u8, &data, &read_sig);

    // Writing again should overwrite the existing file
    var overwrite: [sign_crypto.signature_len]u8 = undefined;
    @memset(overwrite[0..], 0xBB);
    try writeSignatureFileRaw(sig_path, overwrite[0..]);

    const read_overwrite = try readSignatureFile(sig_path);
    try testing.expectEqualSlices(u8, &overwrite, &read_overwrite);
}

test "sign_io: writePublicKeyFile and readPublicKeyFile roundtrip" {
    const testing = std.testing;

    var ctx = mere.Context.init(testing.allocator, "/");
    defer ctx.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(path.currentIo(), &buf);
    const dir = buf[0..dir_len];

    const pub_path = try std.fs.path.join(testing.allocator, &.{ dir, "test.pub" });
    defer testing.allocator.free(pub_path);

    // Prepare public key-sized data
    var pub_key: [sign_crypto.public_key_len]u8 = undefined;
    var i: usize = 0;
    while (i < pub_key.len) : (i += 1) {
        pub_key[i] = 0x55;
    }

    try writePublicKeyFile(&ctx, pub_path, pub_key[0..]);

    const read_pub = try readPublicKeyFile(pub_path);
    try testing.expectEqualSlices(u8, &pub_key, &read_pub);

    // Attempting to write again should return FileAlreadyExists
    try testing.expectError(SignIOError.FileAlreadyExists, writePublicKeyFile(&ctx, pub_path, pub_key[0..]));
}

test "sign_io: readSecretKeyFile rejects invalid sizes" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(path.currentIo(), &buf);
    const dir = buf[0..dir_len];

    const sec_path = try std.fs.path.join(testing.allocator, &.{ dir, "short.key" });
    defer testing.allocator.free(sec_path);

    // Create a too-short file
    const f = try tmp.dir.createFile(path.currentIo(), "short.key", .{});
    try f.writeStreamingAll(path.currentIo(), "short");
    f.close(path.currentIo());

    try testing.expectError(SignIOError.InvalidSize, readSecretKeyFile(sec_path));
}

test "sign_io: oversized fixed-size files are rejected" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(path.currentIo(), &buf);
    const dir = buf[0..dir_len];

    const pub_path = try std.fs.path.join(testing.allocator, &.{ dir, "oversized.pub" });
    defer testing.allocator.free(pub_path);

    const pub_file = try std.Io.Dir.createFileAbsolute(path.currentIo(), pub_path, .{});
    defer pub_file.close(path.currentIo());

    var oversized: [sign_crypto.public_key_len + 1]u8 = undefined;
    @memset(&oversized, 0x33);
    try pub_file.writeStreamingAll(path.currentIo(), &oversized);

    try testing.expectError(SignIOError.InvalidSize, readPublicKeyFile(pub_path));
}

test "sign_io: missing files return FileNotFound" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(path.currentIo(), &buf);
    const dir = buf[0..dir_len];

    const missing_pub = try std.fs.path.join(testing.allocator, &.{ dir, "does-not-exist.pub" });
    defer testing.allocator.free(missing_pub);

    try testing.expectError(SignIOError.FileSystem, readPublicKeyFile(missing_pub));
    try testing.expectError(SignIOError.FileSystem, readSecretKeyFile(missing_pub));
    try testing.expectError(SignIOError.FileSystem, readSignatureFile(missing_pub));
}

test "sign_io: readPublicKeyFile reports permission denied" {
    if (std.os.linux.geteuid() == 0) return error.SkipZigTest;

    const testing = std.testing;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(path.currentIo(), &buf);
    const dir = buf[0..dir_len];

    const pub_path = try std.fs.path.join(testing.allocator, &.{ dir, "restricted.pub" });
    defer testing.allocator.free(pub_path);

    var pub_key: [sign_crypto.public_key_len]u8 = undefined;
    @memset(pub_key[0..], 0x11);

    const file = try std.Io.Dir.createFileAbsolute(path.currentIo(), pub_path, .{});
    defer file.close(path.currentIo());
    try file.writeStreamingAll(path.currentIo(), pub_key[0..]);
    try file.setPermissions(path.currentIo(), .fromMode(0o000));

    try testing.expectError(SignIOError.PermissionDenied, readPublicKeyFile(pub_path));
}

test "sign_io: writePublicKeyFile reports permission denied" {
    if (std.os.linux.geteuid() == 0) return error.SkipZigTest;

    const testing = std.testing;
    var ctx = mere.Context.init(testing.allocator, "/");
    defer ctx.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(path.currentIo(), "ro");
    var ro = try tmp.dir.openDir(path.currentIo(), "ro", .{ .iterate = true });
    defer ro.close(path.currentIo());
    try ro.setPermissions(path.currentIo(), .fromMode(0o555));

    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(path.currentIo(), &buf);
    const dir = buf[0..dir_len];
    const pub_path = try std.fs.path.join(testing.allocator, &.{ dir, "ro", "blocked.pub" });
    defer testing.allocator.free(pub_path);

    var pub_key: [sign_crypto.public_key_len]u8 = undefined;
    @memset(pub_key[0..], 0x44);

    try testing.expectError(SignIOError.PermissionDenied, writePublicKeyFile(&ctx, pub_path, pub_key[0..]));
}

test "sign_io: writeSecretKeyFile reports permission denied" {
    if (std.os.linux.geteuid() == 0) return error.SkipZigTest;

    const testing = std.testing;
    var ctx = mere.Context.init(testing.allocator, "/");
    defer ctx.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(path.currentIo(), "ro");
    var ro = try tmp.dir.openDir(path.currentIo(), "ro", .{ .iterate = true });
    defer ro.close(path.currentIo());
    try ro.setPermissions(path.currentIo(), .fromMode(0o555));

    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(path.currentIo(), &buf);
    const dir = buf[0..dir_len];
    const sec_path = try std.fs.path.join(testing.allocator, &.{ dir, "ro", "blocked.key" });
    defer testing.allocator.free(sec_path);

    var sec_key: [sign_crypto.secret_key_len]u8 = undefined;
    @memset(sec_key[0..], 0x77);

    try testing.expectError(SignIOError.PermissionDenied, writeSecretKeyFile(&ctx, sec_path, sec_key[0..]));
}

test "sign_io: writeSecretKeyFile leaves no partial target on failure" {
    if (std.os.linux.geteuid() == 0) return error.SkipZigTest;

    const testing = std.testing;
    var ctx = mere.Context.init(testing.allocator, "/");
    defer ctx.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(path.currentIo(), "ro");
    var ro = try tmp.dir.openDir(path.currentIo(), "ro", .{ .iterate = true });
    defer ro.close(path.currentIo());
    try ro.setPermissions(path.currentIo(), .fromMode(0o555));

    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(path.currentIo(), &buf);
    const dir = buf[0..dir_len];
    const sec_path = try std.fs.path.join(testing.allocator, &.{ dir, "ro", "blocked.key" });
    defer testing.allocator.free(sec_path);

    var sec_key: [sign_crypto.secret_key_len]u8 = undefined;
    @memset(sec_key[0..], 0x88);

    try testing.expectError(SignIOError.PermissionDenied, writeSecretKeyFile(&ctx, sec_path, sec_key[0..]));
    try testing.expect(!path.fileExists(sec_path));
}

test "sign_io: writeSecretKeyFile creates file with owner-only permissions" {
    const testing = std.testing;

    var ctx = mere.Context.init(testing.allocator, "/");
    defer ctx.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(path.currentIo(), &buf);
    const dir = buf[0..dir_len];
    const sec_path = try std.fs.path.join(testing.allocator, &.{ dir, "secure.key" });
    defer testing.allocator.free(sec_path);

    var sec_key: [sign_crypto.secret_key_len]u8 = undefined;
    @memset(sec_key[0..], 0x99);

    try writeSecretKeyFile(&ctx, sec_path, sec_key[0..]);

    const file = try std.Io.Dir.openFileAbsolute(path.currentIo(), sec_path, .{});
    defer file.close(path.currentIo());
    const stat = try file.stat(path.currentIo());

    try testing.expectEqual(@as(u32, 0o600), stat.permissions.toMode() & 0o777);
}

test "sign_io: wrapped key files reject raw payloads" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(path.currentIo(), &buf);
    const dir = buf[0..dir_len];

    const pub_path = try std.fs.path.join(testing.allocator, &.{ dir, "raw.pub" });
    defer testing.allocator.free(pub_path);

    const file = try std.Io.Dir.createFileAbsolute(path.currentIo(), pub_path, .{});
    defer file.close(path.currentIo());

    var pub_key: [sign_crypto.public_key_len]u8 = undefined;
    @memset(pub_key[0..], 0x12);
    try file.writeStreamingAll(path.currentIo(), pub_key[0..]);

    try testing.expectError(SignIOError.InvalidSize, readPublicKeyFile(pub_path));
}

test "sign_io: a partly written key file is removed and can be written again" {
    const testing = std.testing;
    defer fault_injection.clearForTest();
    var ctx = mere.Context.init(testing.allocator, "/");
    defer ctx.deinit();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = buf[0..try tmp.dir.realPath(path.currentIo(), &buf)];

    const pub_path = try std.fs.path.join(testing.allocator, &.{ dir, "mere.pub" });
    defer testing.allocator.free(pub_path);
    const sec_path = try std.fs.path.join(testing.allocator, &.{ dir, "mere.key" });
    defer testing.allocator.free(sec_path);
    const pub_key: [sign_crypto.public_key_len]u8 = @splat(0x21);
    const sec_key: [sign_crypto.secret_key_len]u8 = @splat(0x42);

    fault_injection.setForTest(.key_file_partly_written, .fail);
    try testing.expectError(SignIOError.FileSystem, writePublicKeyFile(&ctx, pub_path, &pub_key));
    fault_injection.setForTest(.key_file_partly_written, .fail);
    try testing.expectError(SignIOError.FileSystem, writeSecretKeyFile(&ctx, sec_path, &sec_key));
    var it = tmp.dir.iterate();
    try testing.expect(try it.next(path.currentIo()) == null);

    try writePublicKeyFile(&ctx, pub_path, &pub_key);
    try writeSecretKeyFile(&ctx, sec_path, &sec_key);
    try testing.expectEqualSlices(u8, &pub_key, &try readPublicKeyFile(pub_path));
    try testing.expectEqualSlices(u8, &sec_key, &try readSecretKeyFile(sec_path));
}

test "sign_io: a key file that cannot be removed is logged under --verbose" {
    const testing = std.testing;
    var ctx = mere.Context.init(testing.allocator, "/");
    defer ctx.deinit();
    ctx.verbose = true;
    var probe: @import("test_helpers.zig").LogProbe = .{ .needle = "ignored FileNotFound while removing an unfinished key file" };
    ctx.setEmitter(&probe.emitter);
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = buf[0..try tmp.dir.realPath(path.currentIo(), &buf)];
    const missing = try std.fs.path.join(testing.allocator, &.{ dir, "missing.key" });
    defer testing.allocator.free(missing);

    removeKeyFile(&ctx, missing);
    try testing.expectEqual(@as(usize, 1), probe.seen);
}
