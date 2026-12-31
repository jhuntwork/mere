const std = @import("std");
const manifest = @import("manifest.zig");
const errors = @import("errors.zig");
const path_mod = @import("path.zig");
const Context = @import("mere.zig").Context;

const Std = errors.StandardErrors;
pub const ProjectionError = Std.OutOfMemory || Std.FileSystem || Std.PermissionDenied || Std.InvalidInput;

pub const MAGIC: *const [8]u8 = "MEREPRJ1";
pub const SCHEMA_VERSION: u32 = 1;
const MAX_FILE_SIZE: u64 = 64 * 1024 * 1024;
const HEADER_SIZE: usize = 8 + 4 + 4;

pub const Data = struct {
    paths: std.ArrayList([]const u8),
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator) Data {
        return .{
            .paths = .empty,
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *Data) void {
        for (self.paths.items) |path| self.allocator.free(path);
        self.paths.deinit(self.allocator);
    }

    pub fn addPath(self: *Data, path: []const u8) ProjectionError!void {
        try validateProjectionPath(path);
        const path_copy = self.allocator.dupe(u8, path) catch return ProjectionError.OutOfMemory;
        errdefer self.allocator.free(path_copy);
        self.paths.append(self.allocator, path_copy) catch return ProjectionError.OutOfMemory;
    }

    pub fn canonicalize(self: *Data) ProjectionError!void {
        std.mem.sort([]const u8, self.paths.items, {}, lessThan);
        try self.validateCanonical();
    }

    pub fn validateCanonical(self: *const Data) ProjectionError!void {
        var prev: ?[]const u8 = null;
        for (self.paths.items) |path| {
            try validateProjectionPath(path);
            if (prev) |previous| {
                if (!std.mem.lessThan(u8, previous, path)) return ProjectionError.InvalidInput;
            }
            prev = path;
        }
    }

    pub fn encode(self: *const Data, allocator: std.mem.Allocator) ProjectionError![]u8 {
        try self.validateCanonical();

        var total_size: usize = 8 + 4 + 4;
        for (self.paths.items) |path| {
            total_size = std.math.add(usize, total_size, 4) catch return ProjectionError.OutOfMemory;
            total_size = std.math.add(usize, total_size, path.len) catch return ProjectionError.OutOfMemory;
        }

        const buffer = allocator.alloc(u8, total_size) catch return ProjectionError.OutOfMemory;
        errdefer allocator.free(buffer);

        var offset: usize = 0;
        @memcpy(buffer[offset..][0..8], MAGIC);
        offset += 8;

        @memcpy(buffer[offset..][0..4], &std.mem.toBytes(@as(u32, SCHEMA_VERSION)));
        offset += 4;

        const entry_count: u32 = @intCast(self.paths.items.len);
        @memcpy(buffer[offset..][0..4], &std.mem.toBytes(entry_count));
        offset += 4;

        for (self.paths.items) |path| {
            const path_len: u32 = @intCast(path.len);
            @memcpy(buffer[offset..][0..4], &std.mem.toBytes(path_len));
            offset += 4;
            @memcpy(buffer[offset..][0..path.len], path);
            offset += path.len;
        }

        return buffer;
    }

    pub fn decode(allocator: std.mem.Allocator, input: []const u8) ProjectionError!Data {
        if (input.len < HEADER_SIZE) return ProjectionError.InvalidInput;

        var offset: usize = 0;
        if (!std.mem.eql(u8, input[offset..][0..8], MAGIC)) return ProjectionError.InvalidInput;
        offset += 8;

        const schema_version = std.mem.readInt(u32, input[offset..][0..4], .little);
        if (schema_version != SCHEMA_VERSION) return ProjectionError.InvalidInput;
        offset += 4;

        const entry_count = std.mem.readInt(u32, input[offset..][0..4], .little);
        offset += 4;

        // Each entry takes at least its length field. Check before reserving
        // memory for a count the file cannot hold.
        if (entry_count > (input.len - HEADER_SIZE) / 4) return ProjectionError.InvalidInput;

        var data = Data.init(allocator);
        errdefer data.deinit();

        try data.paths.ensureTotalCapacity(allocator, entry_count);

        var i: u32 = 0;
        while (i < entry_count) : (i += 1) {
            if (offset + 4 > input.len) return ProjectionError.InvalidInput;
            const path_len = std.mem.readInt(u32, input[offset..][0..4], .little);
            offset += 4;
            if (offset + path_len > input.len) return ProjectionError.InvalidInput;

            const path_copy = allocator.dupe(u8, input[offset .. offset + path_len]) catch return ProjectionError.OutOfMemory;
            data.paths.append(allocator, path_copy) catch {
                allocator.free(path_copy);
                return ProjectionError.OutOfMemory;
            };
            offset += path_len;
        }

        if (offset != input.len) return ProjectionError.InvalidInput;
        try data.validateCanonical();
        return data;
    }

    pub fn eql(self: *const Data, other: *const Data) bool {
        if (self.paths.items.len != other.paths.items.len) return false;
        for (self.paths.items, other.paths.items) |left, right| {
            if (!std.mem.eql(u8, left, right)) return false;
        }
        return true;
    }
};

pub fn deriveFromPayload(ctx: *Context, dir_path: []const u8) ProjectionError!Data {
    const allocator = ctx.allocator;
    const io = path_mod.currentIo();
    var dir = std.Io.Dir.openDirAbsolute(io, dir_path, .{ .iterate = true }) catch |err| return fsFailure(ctx, err, dir_path, "open the package");
    defer dir.close(io);

    var walker = dir.walk(allocator) catch |err| return fsFailure(ctx, err, dir_path, "list the package");
    defer walker.deinit();

    var data = Data.init(allocator);
    errdefer data.deinit();

    while (true) {
        const maybe_entry = walker.next(io) catch |err| return fsFailure(ctx, err, dir_path, "list the package");
        if (maybe_entry == null) break;
        const entry = maybe_entry.?;
        switch (entry.kind) {
            .directory => continue,
            .file, .sym_link => {},
            // The content hash skips anything else, so nothing vouches for it.
            else => return ctx.failFmt(ProjectionError.InvalidInput, dir_path, "{s} is not a file, directory or symbolic link", .{entry.path}),
        }
        if (isExcludedProjectionPath(entry.path)) continue;
        validateProjectionPath(entry.path) catch |err| return ctx.failFmt(err, dir_path, "a package cannot install {s}", .{entry.path});
        try data.addPath(entry.path);
    }

    try data.canonicalize();
    return data;
}

pub fn validateAgainstPayload(
    ctx: *Context,
    dir_path: []const u8,
    expected: *const Data,
) ProjectionError!void {
    var derived = try deriveFromPayload(ctx, dir_path);
    defer derived.deinit();

    if (!expected.eql(&derived)) return ctx.fail(ProjectionError.InvalidInput, dir_path, "projection.v1 does not match package payload");
}

/// Read the projection index of the package at `dir_path`. Any failure,
/// including a missing index, is recorded with the file's path and what is
/// wrong with it.
pub fn readFile(ctx: *Context, dir_path: []const u8) ProjectionError!Data {
    const allocator = ctx.allocator;
    const io = path_mod.currentIo();
    const projection_path = std.fs.path.join(allocator, &.{ dir_path, manifest.PROJECTION_FILENAME }) catch {
        return ProjectionError.OutOfMemory;
    };
    defer allocator.free(projection_path);

    var file = std.Io.Dir.openFileAbsolute(io, projection_path, .{}) catch |err| {
        if (err == error.FileNotFound) return ctx.fail(ProjectionError.InvalidInput, projection_path, "the package's projection index is missing");
        return fsFailure(ctx, err, projection_path, "open the projection index");
    };
    defer file.close(io);

    const stat = file.stat(io) catch |err| return fsFailure(ctx, err, projection_path, "examine the projection index");
    if (stat.size > MAX_FILE_SIZE) {
        return ctx.failFmt(ProjectionError.InvalidInput, projection_path, "the projection index is larger than {d} bytes", .{MAX_FILE_SIZE});
    }

    const content = allocator.alloc(u8, @intCast(stat.size)) catch return ProjectionError.OutOfMemory;
    defer allocator.free(content);

    const bytes_read = file.readPositionalAll(io, content, 0) catch |err| return fsFailure(ctx, err, projection_path, "read the projection index");
    if (bytes_read != content.len) {
        return ctx.fail(ProjectionError.FileSystem, projection_path, "the projection index changed while it was being read");
    }

    return Data.decode(allocator, content) catch |err| {
        if (err == error.OutOfMemory) return err;
        return ctx.fail(err, projection_path, "this is not a valid projection index");
    };
}

pub fn writeFile(ctx: *Context, dir_path: []const u8, data: *const Data) ProjectionError!void {
    const allocator = ctx.allocator;
    const meta_dir_path = std.fs.path.join(allocator, &.{ dir_path, manifest.META_DIR }) catch {
        return ProjectionError.OutOfMemory;
    };
    defer allocator.free(meta_dir_path);
    path_mod.ensureDirExists(meta_dir_path) catch |err| return fsFailure(ctx, err, meta_dir_path, "create the metadata directory");

    const projection_path = std.fs.path.join(allocator, &.{ dir_path, manifest.PROJECTION_FILENAME }) catch {
        return ProjectionError.OutOfMemory;
    };
    defer allocator.free(projection_path);

    const encoded = try data.encode(allocator);
    defer allocator.free(encoded);

    var file = std.Io.Dir.createFileAbsolute(path_mod.currentIo(), projection_path, .{ .truncate = true }) catch |err| return fsFailure(ctx, err, projection_path, "create projection.v1");
    defer file.close(path_mod.currentIo());
    file.writeStreamingAll(path_mod.currentIo(), encoded) catch |err| return fsFailure(ctx, err, projection_path, "write projection.v1");
}

fn lessThan(_: void, left: []const u8, right: []const u8) bool {
    return std.mem.lessThan(u8, left, right);
}

fn isExcludedProjectionPath(path: []const u8) bool {
    return std.mem.eql(u8, path, manifest.META_DIR) or
        std.mem.startsWith(u8, path, manifest.META_DIR ++ "/") or
        std.mem.eql(u8, path, "etc") or
        std.mem.startsWith(u8, path, "etc/");
}

fn validateProjectionPath(path: []const u8) ProjectionError!void {
    if (path.len == 0) return ProjectionError.InvalidInput;
    if (path[0] == '/' or path[path.len - 1] == '/') return ProjectionError.InvalidInput;
    if (isExcludedProjectionPath(path)) return ProjectionError.InvalidInput;
    if (std.mem.eql(u8, path, "usr/local") or std.mem.startsWith(u8, path, "usr/local/")) {
        return ProjectionError.InvalidInput;
    }

    var components = std.mem.tokenizeScalar(u8, path, '/');
    var count: usize = 0;
    while (components.next()) |component| {
        count += 1;
        if (component.len == 0) return ProjectionError.InvalidInput;
        if (std.mem.eql(u8, component, ".") or std.mem.eql(u8, component, "..")) {
            return ProjectionError.InvalidInput;
        }
    }
    if (count == 0) return ProjectionError.InvalidInput;
}

/// `mapFsError` for a failed operation on `subject`, recording what was being
/// done and why it failed.
fn fsFailure(ctx: *Context, err: anyerror, subject: []const u8, comptime doing: []const u8) ProjectionError {
    return ctx.failFmt(mapFsError(err), subject, "failed to " ++ doing ++ " ({s})", .{@errorName(err)});
}

fn mapFsError(err: anyerror) ProjectionError {
    return switch (err) {
        error.OutOfMemory => ProjectionError.OutOfMemory,
        error.AccessDenied, error.PermissionDenied => ProjectionError.PermissionDenied,
        error.BadPathName, error.NameTooLong, error.InvalidUtf8 => ProjectionError.InvalidInput,
        else => ProjectionError.FileSystem,
    };
}

test "deriveFromPayload collects canonical leaf paths and excludes profile-special paths" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const root = try std.fs.path.join(test_env.ctx.allocator, &.{ test_env.path, "projection-root" });
    defer test_env.ctx.allocator.free(root);
    try path_mod.ensureDirExists(root);

    const bin_path = try std.fs.path.join(test_env.ctx.allocator, &.{ root, "usr", "bin", "tool" });
    defer test_env.ctx.allocator.free(bin_path);
    try path_mod.ensureDirExists(std.fs.path.dirname(bin_path).?);
    var bin_file = try std.Io.Dir.createFileAbsolute(path_mod.currentIo(), bin_path, .{});
    defer bin_file.close(path_mod.currentIo());
    try bin_file.writeStreamingAll(path_mod.currentIo(), "tool");

    const etc_path = try std.fs.path.join(test_env.ctx.allocator, &.{ root, "etc", "config.conf" });
    defer test_env.ctx.allocator.free(etc_path);
    try path_mod.ensureDirExists(std.fs.path.dirname(etc_path).?);
    var etc_file = try std.Io.Dir.createFileAbsolute(path_mod.currentIo(), etc_path, .{});
    defer etc_file.close(path_mod.currentIo());
    try etc_file.writeStreamingAll(path_mod.currentIo(), "config");

    const defaults_path = try std.fs.path.join(test_env.ctx.allocator, &.{ root, "etc-defaults", "myapp", "config.conf" });
    defer test_env.ctx.allocator.free(defaults_path);
    try path_mod.ensureDirExists(std.fs.path.dirname(defaults_path).?);
    var defaults_file = try std.Io.Dir.createFileAbsolute(path_mod.currentIo(), defaults_path, .{});
    defer defaults_file.close(path_mod.currentIo());
    try defaults_file.writeStreamingAll(path_mod.currentIo(), "template");

    const meta_path = try std.fs.path.join(test_env.ctx.allocator, &.{ root, manifest.META_KDL_FILENAME });
    defer test_env.ctx.allocator.free(meta_path);
    try path_mod.ensureDirExists(std.fs.path.dirname(meta_path).?);
    var meta_file = try std.Io.Dir.createFileAbsolute(path_mod.currentIo(), meta_path, .{});
    defer meta_file.close(path_mod.currentIo());
    try meta_file.writeStreamingAll(path_mod.currentIo(), "ignored");

    var data = try deriveFromPayload(&test_env.ctx, root);
    defer data.deinit();

    try std.testing.expectEqual(@as(usize, 2), data.paths.items.len);
    try std.testing.expectEqualStrings("etc-defaults/myapp/config.conf", data.paths.items[0]);
    try std.testing.expectEqualStrings("usr/bin/tool", data.paths.items[1]);
}

test "deriveFromPayload rejects usr/local paths" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const root = try std.fs.path.join(test_env.ctx.allocator, &.{ test_env.path, "projection-root-usr-local" });
    defer test_env.ctx.allocator.free(root);
    try path_mod.ensureDirExists(root);
    const local_path = try std.fs.path.join(test_env.ctx.allocator, &.{ root, "usr", "local", "bin", "tool" });
    defer test_env.ctx.allocator.free(local_path);

    try path_mod.ensureDirExists(std.fs.path.dirname(local_path).?);
    var local_file = try std.Io.Dir.createFileAbsolute(path_mod.currentIo(), local_path, .{});
    defer local_file.close(path_mod.currentIo());
    try local_file.writeStreamingAll(path_mod.currentIo(), "tool");

    try std.testing.expectError(ProjectionError.InvalidInput, deriveFromPayload(&test_env.ctx, root));
}

test "decode rejects an entry count the file cannot hold without reserving memory for it" {
    var data = Data.init(std.testing.allocator);
    defer data.deinit();
    try data.addPath("usr/bin/tool");
    const encoded = try data.encode(std.testing.allocator);
    defer std.testing.allocator.free(encoded);
    std.mem.writeInt(u32, encoded[12..16], std.math.maxInt(u32), .little);
    // Any allocation would fail with OutOfMemory instead.
    try std.testing.expectError(ProjectionError.InvalidInput, Data.decode(std.testing.failing_allocator, encoded));
}

test "projection.v1 round-trips canonical path tables" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    var data = Data.init(test_env.ctx.allocator);
    defer data.deinit();
    try data.addPath("usr/share/doc/readme.txt");
    try data.addPath("usr/bin/tool");
    try data.canonicalize();

    const root = try std.fs.path.join(test_env.ctx.allocator, &.{ test_env.path, "projection-roundtrip" });
    defer test_env.ctx.allocator.free(root);
    try path_mod.ensureDirExists(root);
    try writeFile(&test_env.ctx, root, &data);

    var decoded = try readFile(&test_env.ctx, root);
    defer decoded.deinit();

    try std.testing.expect(data.eql(&decoded));
    try std.testing.expectEqualStrings("usr/bin/tool", decoded.paths.items[0]);
    try std.testing.expectEqualStrings("usr/share/doc/readme.txt", decoded.paths.items[1]);
}

test "a projection index that does not fit on the disk says so" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }
    const ctx = &test_env.ctx;
    const io = path_mod.currentIo();
    try test_env.tmp.dir.createDirPath(io, ".mere");
    try test_env.tmp.dir.symLink(io, "/dev/full", ".mere/projection.v1", .{});
    var data = Data.init(ctx.allocator);
    defer data.deinit();
    try data.addPath("usr/bin/tool");
    try std.testing.expectError(error.FileSystem, writeFile(ctx, test_env.path, &data));
    try errors.expectExplained(ctx, error.FileSystem, .{ .subject = ".mere/projection.v1", .details = "NoSpaceLeft" });
}

test "a projection index that cannot be used says why" {
    var env = try @import("test_helpers.zig").createTestEnv();
    defer {
        env.cleanup();
        std.testing.allocator.destroy(env);
    }
    const ctx = &env.ctx;
    const io = path_mod.currentIo();

    try std.testing.expectError(ProjectionError.InvalidInput, readFile(ctx, env.path));
    try errors.expectExplained(ctx, ProjectionError.InvalidInput, .{ .subject = ".mere/projection.v1", .details = "missing" });

    try env.tmp.dir.createDirPath(io, ".mere/projection.v1");
    try std.testing.expectError(ProjectionError.FileSystem, readFile(ctx, env.path));
    try errors.expectExplained(ctx, ProjectionError.FileSystem, .{ .subject = ".mere/projection.v1", .details = "(IsDir)" });
    try env.tmp.dir.deleteDir(io, ".mere/projection.v1");

    try env.tmp.dir.writeFile(io, .{ .sub_path = ".mere/projection.v1", .data = "damaged" });
    try std.testing.expectError(ProjectionError.InvalidInput, readFile(ctx, env.path));
    try errors.expectExplained(ctx, ProjectionError.InvalidInput, .{ .subject = ".mere/projection.v1", .details = "not a valid projection index" });
}
