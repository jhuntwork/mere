const std = @import("std");
const mere = @import("mere.zig");
const fault_injection = @import("fault_injection.zig");
const sign_crypto = @import("sign_crypto.zig");
const path = @import("path.zig");
const errors = @import("errors.zig");
const publish = @import("publish.zig");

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

/// Explain that a step on `file_path` failed, naming the system error, and
/// return the error that stands for it.
fn stepFailure(ctx: *mere.Context, err: anyerror, file_path: []const u8, comptime step: []const u8) SignIOError {
    const failure: SignIOError = switch (err) {
        error.AccessDenied, error.PermissionDenied => error.PermissionDenied,
        error.OutOfMemory => error.OutOfMemory,
        error.NameTooLong, error.InvalidUtf8, error.BadPathName => error.InvalidInput,
        else => error.FileSystem,
    };
    return ctx.failFmt(failure, file_path, "failed to " ++ step ++ " ({s})", .{@errorName(err)});
}

fn readKeyFile(
    ctx: *mere.Context,
    comptime kind: KeyKind,
    comptime N: usize,
    file_path: []const u8,
) SignIOError![N]u8 {
    const what = @tagName(kind) ++ " key file";
    const io = path.currentIo();
    const file = path.openExistingFile(file_path) catch |err| return stepFailure(ctx, err, file_path, "open the " ++ what);
    defer file.close(io);

    var data: [key_header_size + N + 1]u8 = undefined;
    const n = file.readPositionalAll(io, &data, 0) catch |err| return stepFailure(ctx, err, file_path, "read the " ++ what);
    const header = data[0..key_header_size];
    const wrong: ?[]const u8 = if (n < header.len or !std.mem.eql(u8, header[0..key_magic.len], key_magic[0..]))
        "it has no key header"
    else if (header[8] != key_version)
        "its version is not supported"
    else if (header[9] != @backingInt(kind))
        "it holds another kind of key"
    else if (header[10] != key_algorithm_ed25519)
        "its algorithm is not supported"
    else if (std.mem.readInt(u32, header[12..16], .little) != N or n != key_header_size + N)
        "its length is wrong"
    else
        null;
    if (wrong) |why| return ctx.failFmt(SignIOError.InvalidSize, file_path, "not a Mere " ++ what ++ ": {s}", .{why});
    return data[key_header_size..][0..N].*;
}

/// Remove a key file this process created but cannot keep.
pub fn removeKeyFile(ctx: *mere.Context, file_path: []const u8) void {
    const io = path.currentIo();
    ctx.ignore(if (std.fs.path.isAbsolute(file_path))
        std.Io.Dir.deleteFileAbsolute(io, file_path)
    else
        std.Io.Dir.cwd().deleteFile(io, file_path), "removing an unfinished key file");
}

/// Write a key to `file_path` and make it durable. Whatever is already there
/// is kept, even a file that cannot be read. The key only appears when it is
/// complete, so a failure leaves nothing that could be taken for a key or be
/// in the way of another attempt.
fn writeKeyFile(
    ctx: *mere.Context,
    comptime kind: KeyKind,
    comptime N: usize,
    file_path: []const u8,
    data: []const u8,
    permissions: std.Io.File.Permissions,
) SignIOError!void {
    if (data.len != N) return ctx.fail(SignIOError.InvalidSize, file_path, "the key has the wrong length");
    const io = path.currentIo();
    var header: [key_header_size]u8 = @splat(0);
    @memcpy(header[0..key_magic.len], key_magic[0..]);
    header[8] = key_version;
    header[9] = @backingInt(kind);
    header[10] = key_algorithm_ed25519;
    std.mem.writeInt(u32, header[12..16], N, .little);

    path.ensureParent(file_path) catch |err| return stepFailure(ctx, err, file_path, "create the directory for the key file");
    var dir = std.Io.Dir.cwd().openDir(io, std.fs.path.dirname(file_path) orelse ".", .{}) catch |err|
        return stepFailure(ctx, err, file_path, "open the directory for the key file");
    defer dir.close(io);

    var staged = publish.beginFile(ctx, dir, std.fs.path.basename(file_path), .{
        .replace = false,
        .permissions = permissions,
    }) catch |err| return stepFailure(ctx, err, file_path, "create the key file");
    defer staged.abort();
    staged.file.writeStreamingAll(io, &header) catch |err| return stepFailure(ctx, err, file_path, "write the key file");
    fault_injection.hit(.key_file_partly_written) catch |err| return stepFailure(ctx, err, file_path, "write the key file");
    staged.file.writeStreamingAll(io, data) catch |err| return stepFailure(ctx, err, file_path, "write the key file");
    const outcome = staged.publish() catch |err| {
        if (err == error.PublishedNotDurable) removeKeyFile(ctx, file_path);
        return stepFailure(ctx, err, file_path, "save the key file");
    };
    if (outcome == .exists) return ctx.fail(SignIOError.FileAlreadyExists, file_path, "the key file already exists, and is never overwritten");
}

pub fn readPublicKeyFile(ctx: *mere.Context, file_path: []const u8) SignIOError![sign_crypto.public_key_len]u8 {
    return readKeyFile(ctx, .public, sign_crypto.public_key_len, file_path);
}

pub fn readSecretKeyFile(ctx: *mere.Context, file_path: []const u8) SignIOError![sign_crypto.secret_key_len]u8 {
    return readKeyFile(ctx, .secret, sign_crypto.secret_key_len, file_path);
}

pub fn readSignatureFile(ctx: *mere.Context, file_path: []const u8) SignIOError![sign_crypto.signature_len]u8 {
    const N = sign_crypto.signature_len;
    const io = path.currentIo();
    const file = path.openExistingFile(file_path) catch |err| return stepFailure(ctx, err, file_path, "open the signature file");
    defer file.close(io);
    var data: [N + 1]u8 = undefined;
    const n = file.readPositionalAll(io, &data, 0) catch |err| return stepFailure(ctx, err, file_path, "read the signature file");
    if (n != N) return ctx.fail(SignIOError.InvalidSize, file_path, std.fmt.comptimePrint("not a signature file: it must be {d} bytes", .{N}));
    return data[0..N].*;
}

/// The contents of `file_path`, owned by the caller. `what` names the file in
/// the record of a failure, as in "manifest" or "signature file".
pub fn readRawFile(ctx: *mere.Context, file_path: []const u8, comptime what: []const u8) SignIOError![]u8 {
    const io = path.currentIo();
    const file = path.openExistingFile(file_path) catch |err| return stepFailure(ctx, err, file_path, "open the " ++ what);
    defer file.close(io);

    const stat = file.stat(io) catch |err| return stepFailure(ctx, err, file_path, "read the " ++ what);
    if (stat.size > 1024 * 1024) return ctx.fail(SignIOError.InvalidSize, file_path, "the " ++ what ++ " is larger than 1 MiB");

    const buffer = try ctx.allocator.alloc(u8, @intCast(stat.size));
    errdefer ctx.allocator.free(buffer);
    const n = file.readPositionalAll(io, buffer, 0) catch |err| return stepFailure(ctx, err, file_path, "read the " ++ what);
    if (n != buffer.len) return ctx.fail(SignIOError.FileSystem, file_path, "the " ++ what ++ " changed while it was read");
    return buffer;
}

pub fn writeSignatureFileRaw(ctx: *mere.Context, file_path: []const u8, data: []const u8) SignIOError!void {
    if (data.len != sign_crypto.signature_len) return ctx.fail(SignIOError.InvalidSize, file_path, "the signature has the wrong length");
    const io = path.currentIo();
    path.ensureParent(file_path) catch |err| return stepFailure(ctx, err, file_path, "create the directory for the signature file");
    const out = (if (std.fs.path.isAbsolute(file_path))
        std.Io.Dir.createFileAbsolute(io, file_path, .{ .truncate = true })
    else
        std.Io.Dir.cwd().createFile(io, file_path, .{ .truncate = true })) catch |err| return stepFailure(ctx, err, file_path, "create the signature file");
    defer out.close(io);
    out.writeStreamingAll(io, data) catch |err| return stepFailure(ctx, err, file_path, "write the signature file");
}

pub fn writePublicKeyFile(ctx: *mere.Context, file_path: []const u8, data: []const u8) SignIOError!void {
    return writeKeyFile(ctx, .public, sign_crypto.public_key_len, file_path, data, .default_file);
}

/// The file is readable by its owner only.
pub fn writeSecretKeyFile(ctx: *mere.Context, file_path: []const u8, data: []const u8) SignIOError!void {
    return writeKeyFile(ctx, .secret, sign_crypto.secret_key_len, file_path, data, .fromMode(0o600));
}

test "sign_io: writeSignatureFileRaw and readSignatureFile roundtrip" {
    const testing = std.testing;
    var ctx = mere.Context.init(testing.allocator, "/");
    defer ctx.deinit();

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

    try writeSignatureFileRaw(&ctx, sig_path, data[0..]);

    const read_sig = try readSignatureFile(&ctx, sig_path);
    try testing.expectEqualSlices(u8, &data, &read_sig);

    // Writing again should overwrite the existing file
    var overwrite: [sign_crypto.signature_len]u8 = undefined;
    @memset(overwrite[0..], 0xBB);
    try writeSignatureFileRaw(&ctx, sig_path, overwrite[0..]);

    const read_overwrite = try readSignatureFile(&ctx, sig_path);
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

    const read_pub = try readPublicKeyFile(&ctx, pub_path);
    try testing.expectEqualSlices(u8, &pub_key, &read_pub);

    // Attempting to write again should return FileAlreadyExists
    try testing.expectError(SignIOError.FileAlreadyExists, writePublicKeyFile(&ctx, pub_path, pub_key[0..]));
}

test "sign_io: readSecretKeyFile rejects invalid sizes" {
    const testing = std.testing;
    var ctx = mere.Context.init(testing.allocator, "/");
    defer ctx.deinit();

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

    try testing.expectError(SignIOError.InvalidSize, readSecretKeyFile(&ctx, sec_path));
}

test "sign_io: oversized fixed-size files are rejected" {
    const testing = std.testing;
    var ctx = mere.Context.init(testing.allocator, "/");
    defer ctx.deinit();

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

    try testing.expectError(SignIOError.InvalidSize, readPublicKeyFile(&ctx, pub_path));
}

test "sign_io: missing files return FileNotFound" {
    const testing = std.testing;
    var ctx = mere.Context.init(testing.allocator, "/");
    defer ctx.deinit();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(path.currentIo(), &buf);
    const dir = buf[0..dir_len];

    const missing_pub = try std.fs.path.join(testing.allocator, &.{ dir, "does-not-exist.pub" });
    defer testing.allocator.free(missing_pub);

    try testing.expectError(SignIOError.FileSystem, readPublicKeyFile(&ctx, missing_pub));
    try testing.expectError(SignIOError.FileSystem, readSecretKeyFile(&ctx, missing_pub));
    try testing.expectError(SignIOError.FileSystem, readSignatureFile(&ctx, missing_pub));
}

test "sign_io: readPublicKeyFile reports permission denied" {
    if (std.os.linux.geteuid() == 0) return error.SkipZigTest;

    const testing = std.testing;
    var ctx = mere.Context.init(testing.allocator, "/");
    defer ctx.deinit();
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

    try testing.expectError(SignIOError.PermissionDenied, readPublicKeyFile(&ctx, pub_path));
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
    var ctx = mere.Context.init(testing.allocator, "/");
    defer ctx.deinit();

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

    try testing.expectError(SignIOError.InvalidSize, readPublicKeyFile(&ctx, pub_path));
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
    try testing.expectEqualSlices(u8, &pub_key, &try readPublicKeyFile(&ctx, pub_path));
    try testing.expectEqualSlices(u8, &sec_key, &try readSecretKeyFile(&ctx, sec_path));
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

test "sign_io: a key that cannot be made durable is removed and can be written again" {
    const testing = std.testing;
    defer fault_injection.clearForTest();
    var ctx = mere.Context.init(testing.allocator, "/");
    defer ctx.deinit();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = buf[0..try tmp.dir.realPath(path.currentIo(), &buf)];
    const key_path = try std.fs.path.join(testing.allocator, &.{ dir, "mere.key" });
    defer testing.allocator.free(key_path);
    const key: [sign_crypto.secret_key_len]u8 = @splat(0x42);

    fault_injection.setForTest(.publish_file_after_rename, .fail);
    try testing.expectError(SignIOError.FileSystem, writeSecretKeyFile(&ctx, key_path, &key));
    try errors.expectExplained(&ctx, error.FileSystem, .{ .subject = "mere.key", .details = "PublishedNotDurable" });
    var it = tmp.dir.iterate();
    try testing.expect(try it.next(path.currentIo()) == null);
    try writeSecretKeyFile(&ctx, key_path, &key);
}
