const std = @import("std");
const errors = @import("errors.zig");
const path_mod = @import("path.zig");
const Context = @import("mere.zig").Context;

const Std = errors.StandardErrors;
pub const PathSafetyError = Std.OutOfMemory || Std.FileSystem || Std.InvalidInput || error{
    ChainTooDeep, // Exceeded max depth (64)
    SymlinkLoop, // Detected cycle in symlink chain
    EscapesBoundary, // Symlink target escapes allowed boundary
    InvalidSymlink, // Malformed or unreadable symlink
};

pub const MAX_SYMLINK_DEPTH: u32 = 64;

pub const ResolveResult = struct {
    path: []const u8,
    is_symlink: bool,
    depth: u32,
};

pub fn resolveWithinBoundary(
    allocator: std.mem.Allocator,
    start_path: []const u8,
    boundary: []const u8,
) PathSafetyError!ResolveResult {
    if (start_path.len == 0 or boundary.len == 0) {
        return PathSafetyError.InvalidInput;
    }
    if (!std.fs.path.isAbsolute(start_path) or !std.fs.path.isAbsolute(boundary)) {
        return PathSafetyError.InvalidInput;
    }

    var visited = std.StringHashMap(void).init(allocator);
    defer {
        var it = visited.keyIterator();
        while (it.next()) |key| {
            allocator.free(key.*);
        }
        visited.deinit();
    }

    var current: []const u8 = try allocator.dupe(u8, start_path);

    var depth: u32 = 0;

    while (depth < MAX_SYMLINK_DEPTH) {
        const normalized = normalizePath(allocator, current) catch |err| {
            allocator.free(current);
            return err;
        };
        allocator.free(current);
        current = normalized;

        if (!isWithinBoundary(current, boundary)) {
            allocator.free(current);
            return PathSafetyError.EscapesBoundary;
        }

        if (visited.contains(current)) {
            allocator.free(current);
            return PathSafetyError.SymlinkLoop;
        }

        const visited_key = allocator.dupe(u8, current) catch {
            allocator.free(current);
            return PathSafetyError.OutOfMemory;
        };
        visited.put(visited_key, {}) catch {
            allocator.free(visited_key);
            allocator.free(current);
            return PathSafetyError.OutOfMemory;
        };

        const target = readSymlinkAlloc(allocator, current) catch |err| {
            return switch (err) {
                error.NotLink => {
                    return ResolveResult{
                        .path = current,
                        .is_symlink = false,
                        .depth = depth,
                    };
                },
                error.OutOfMemory => {
                    allocator.free(current);
                    return PathSafetyError.OutOfMemory;
                },
                else => {
                    return ResolveResult{
                        .path = current,
                        .is_symlink = false,
                        .depth = depth,
                    };
                },
            };
        };
        defer allocator.free(target);

        const next_path = resolveSymlinkTarget(allocator, current, target) catch |err| {
            allocator.free(current);
            return err;
        };
        allocator.free(current);
        current = next_path;

        depth += 1;
    }

    allocator.free(current);
    return PathSafetyError.ChainTooDeep;
}

pub fn isWithinBoundary(p: []const u8, boundary: []const u8) bool {
    if (!std.mem.startsWith(u8, p, boundary)) {
        return false;
    }
    if (p.len > boundary.len) {
        return p[boundary.len] == '/';
    }
    return true;
}

fn normalizePath(allocator: std.mem.Allocator, path: []const u8) PathSafetyError![]const u8 {
    const resolved = std.fs.path.resolve(allocator, &[_][]const u8{path}) catch {
        return PathSafetyError.OutOfMemory;
    };
    return resolved;
}

fn resolveSymlinkTarget(
    allocator: std.mem.Allocator,
    symlink_path: []const u8,
    target: []const u8,
) PathSafetyError![]const u8 {
    if (std.fs.path.isAbsolute(target)) {
        return normalizePath(allocator, target);
    }

    const parent = std.fs.path.dirname(symlink_path) orelse "/";

    const joined = std.fs.path.join(allocator, &[_][]const u8{ parent, target }) catch {
        return PathSafetyError.OutOfMemory;
    };
    defer allocator.free(joined);

    return normalizePath(allocator, joined);
}

fn readSymlinkAlloc(allocator: std.mem.Allocator, path: []const u8) ![]const u8 {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const len = try std.Io.Dir.readLinkAbsolute(path_mod.currentIo(), path, &buf);
    return try allocator.dupe(u8, buf[0..len]);
}

pub fn validateStorePayload(
    ctx: *Context,
    store_root: []const u8,
) PathSafetyError!void {
    const allocator = ctx.allocator;
    const io = path_mod.currentIo();
    var dir = std.Io.Dir.openDirAbsolute(io, store_root, .{ .iterate = true }) catch |err|
        return ctx.failFmt(PathSafetyError.FileSystem, store_root, "failed to open the directory to check its symlinks ({s})", .{@errorName(err)});
    defer dir.close(io);

    var walker = dir.walk(allocator) catch {
        return PathSafetyError.OutOfMemory;
    };
    defer walker.deinit();

    while (true) {
        const entry = walker.next(io) catch |err| {
            if (err == error.OutOfMemory) return PathSafetyError.OutOfMemory;
            return ctx.failFmt(PathSafetyError.FileSystem, store_root, "failed to list the directory to check its symlinks ({s})", .{@errorName(err)});
        };
        if (entry == null) break;
        const e = entry.?;

        if (e.kind == .sym_link) {
            const full_path = std.fs.path.join(allocator, &[_][]const u8{ store_root, e.path }) catch {
                return PathSafetyError.OutOfMemory;
            };
            defer allocator.free(full_path);

            const result = try resolveWithinBoundary(allocator, full_path, store_root);
            allocator.free(result.path);
        }
    }
}

pub fn validateProfileSymlink(
    allocator: std.mem.Allocator,
    symlink_dest: []const u8,
    symlink_target: []const u8,
    profile_root: []const u8,
    store_root: []const u8,
) PathSafetyError!void {
    const normalized_dest = std.fs.path.resolve(allocator, &[_][]const u8{symlink_dest}) catch {
        return PathSafetyError.OutOfMemory;
    };
    defer allocator.free(normalized_dest);

    const normalized_target = std.fs.path.resolve(allocator, &[_][]const u8{symlink_target}) catch {
        return PathSafetyError.OutOfMemory;
    };
    defer allocator.free(normalized_target);

    const normalized_profile_root = std.fs.path.resolve(allocator, &[_][]const u8{profile_root}) catch {
        return PathSafetyError.OutOfMemory;
    };
    defer allocator.free(normalized_profile_root);

    const normalized_store_root = std.fs.path.resolve(allocator, &[_][]const u8{store_root}) catch {
        return PathSafetyError.OutOfMemory;
    };
    defer allocator.free(normalized_store_root);

    if (!isWithinBoundary(normalized_dest, normalized_profile_root)) {
        return PathSafetyError.EscapesBoundary;
    }

    if (!isWithinBoundary(normalized_target, normalized_store_root)) {
        return PathSafetyError.EscapesBoundary;
    }
}

// Tests

test "isWithinBoundary basic cases" {
    // Exact match
    try std.testing.expect(isWithinBoundary("/mere/store", "/mere/store"));

    // Subdirectory
    try std.testing.expect(isWithinBoundary("/mere/store/pkg", "/mere/store"));
    try std.testing.expect(isWithinBoundary("/mere/store/a/b/c", "/mere/store"));

    // Not within
    try std.testing.expect(!isWithinBoundary("/mere/other", "/mere/store"));
    try std.testing.expect(!isWithinBoundary("/etc/passwd", "/mere/store"));

    // Partial prefix (not a valid subdirectory)
    try std.testing.expect(!isWithinBoundary("/mere/store2", "/mere/store"));
    try std.testing.expect(!isWithinBoundary("/mere/storefoo", "/mere/store"));
}

test "normalizePath collapses dots" {
    const allocator = std.testing.allocator;

    const p1 = try normalizePath(allocator, "/a/b/../c");
    defer allocator.free(p1);
    try std.testing.expectEqualStrings("/a/c", p1);

    const p2 = try normalizePath(allocator, "/a/./b/./c");
    defer allocator.free(p2);
    try std.testing.expectEqualStrings("/a/b/c", p2);

    const p3 = try normalizePath(allocator, "/a//b///c");
    defer allocator.free(p3);
    try std.testing.expectEqualStrings("/a/b/c", p3);
}

test "resolveSymlinkTarget absolute target" {
    const allocator = std.testing.allocator;

    const result = try resolveSymlinkTarget(allocator, "/foo/bar/link", "/absolute/target");
    defer allocator.free(result);
    try std.testing.expectEqualStrings("/absolute/target", result);
}

test "resolveSymlinkTarget relative target" {
    const allocator = std.testing.allocator;

    const result = try resolveSymlinkTarget(allocator, "/foo/bar/link", "../baz");
    defer allocator.free(result);
    try std.testing.expectEqualStrings("/foo/baz", result);
}

test "resolveWithinBoundary rejects escape via .." {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const allocator = test_env.ctx.allocator;

    // Create directory structure
    const boundary = try std.fs.path.join(allocator, &.{ test_env.path, "boundary" });
    defer allocator.free(boundary);
    const subdir = try std.fs.path.join(allocator, &.{ boundary, "subdir" });
    defer allocator.free(subdir);
    try path_mod.ensureDirExists(subdir);

    // Create a symlink that escapes via ..
    const escape_link = try std.fs.path.join(allocator, &.{ subdir, "escape" });
    defer allocator.free(escape_link);

    // Create symlink pointing outside boundary
    var dir = try path_mod.openExistingDir(subdir);
    defer dir.close(path_mod.currentIo());
    try dir.symLink(path_mod.currentIo(), "../../outside", "escape", .{});

    // Should fail with EscapesBoundary
    const result = resolveWithinBoundary(allocator, escape_link, boundary);
    try std.testing.expectError(PathSafetyError.EscapesBoundary, result);
}

test "resolveWithinBoundary succeeds for valid internal symlink" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const allocator = test_env.ctx.allocator;

    // Create directory structure
    const boundary = try std.fs.path.join(allocator, &.{ test_env.path, "boundary" });
    defer allocator.free(boundary);
    const subdir = try std.fs.path.join(allocator, &.{ boundary, "subdir" });
    defer allocator.free(subdir);
    try path_mod.ensureDirExists(subdir);

    // Create a target file
    const target_file = try std.fs.path.join(allocator, &.{ boundary, "target.txt" });
    defer allocator.free(target_file);
    {
        var f = try std.Io.Dir.createFileAbsolute(path_mod.currentIo(), target_file, .{});
        f.close(path_mod.currentIo());
    }

    // Create symlink pointing to target within boundary
    const link_path = try std.fs.path.join(allocator, &.{ subdir, "link" });
    defer allocator.free(link_path);

    var dir = try path_mod.openExistingDir(subdir);
    defer dir.close(path_mod.currentIo());
    try dir.symLink(path_mod.currentIo(), "../target.txt", "link", .{});

    // Should succeed
    const result = try resolveWithinBoundary(allocator, link_path, boundary);
    defer allocator.free(result.path);

    try std.testing.expectEqualStrings(target_file, result.path);
    try std.testing.expect(!result.is_symlink);
    try std.testing.expectEqual(@as(u32, 1), result.depth);
}

test "resolveWithinBoundary detects loops" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const allocator = test_env.ctx.allocator;

    // Create directory
    const dir_path = try std.fs.path.join(allocator, &.{ test_env.path, "loopdir" });
    defer allocator.free(dir_path);
    try path_mod.ensureDirExists(dir_path);

    // Create symlink loop: a -> b, b -> a
    var dir = try path_mod.openExistingDir(dir_path);
    defer dir.close(path_mod.currentIo());
    try dir.symLink(path_mod.currentIo(), "b", "a", .{});
    try dir.symLink(path_mod.currentIo(), "a", "b", .{});

    const link_a = try std.fs.path.join(allocator, &.{ dir_path, "a" });
    defer allocator.free(link_a);

    // Should fail with SymlinkLoop
    const result = resolveWithinBoundary(allocator, link_a, dir_path);
    try std.testing.expectError(PathSafetyError.SymlinkLoop, result);
}

test "validateProfileSymlink rejects destination outside profile" {
    const result = validateProfileSymlink(
        std.testing.allocator,
        "/etc/passwd", // outside profile
        "/mere/store/pkg/file",
        "/mere/profiles/system/gen-1",
        "/mere/store",
    );
    try std.testing.expectError(PathSafetyError.EscapesBoundary, result);
}

test "validateProfileSymlink rejects target outside store" {
    const result = validateProfileSymlink(
        std.testing.allocator,
        "/mere/profiles/system/gen-1/bin/foo",
        "/etc/evil", // outside store
        "/mere/profiles/system/gen-1",
        "/mere/store",
    );
    try std.testing.expectError(PathSafetyError.EscapesBoundary, result);
}

test "validateProfileSymlink accepts valid symlink" {
    try validateProfileSymlink(
        std.testing.allocator,
        "/mere/profiles/system/gen-1/bin/foo",
        "/mere/store/abc123-pkg-1.0/bin/foo",
        "/mere/profiles/system/gen-1",
        "/mere/store",
    );
}

test "validateProfileSymlink rejects normalized destination escape" {
    const result = validateProfileSymlink(
        std.testing.allocator,
        "/mere/profiles/system/gen-1/../outside/bin/foo",
        "/mere/store/abc123-pkg-1.0/bin/foo",
        "/mere/profiles/system/gen-1",
        "/mere/store",
    );
    try std.testing.expectError(PathSafetyError.EscapesBoundary, result);
}

test "validateProfileSymlink rejects normalized target escape" {
    const result = validateProfileSymlink(
        std.testing.allocator,
        "/mere/profiles/system/gen-1/bin/foo",
        "/mere/store/../etc/evil",
        "/mere/profiles/system/gen-1",
        "/mere/store",
    );
    try std.testing.expectError(PathSafetyError.EscapesBoundary, result);
}

test "validateStorePayload with valid symlinks" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const allocator = test_env.ctx.allocator;

    // Create a mock store root
    const store_root = try std.fs.path.join(allocator, &.{ test_env.path, "store" });
    defer allocator.free(store_root);
    const lib_dir = try std.fs.path.join(allocator, &.{ store_root, "lib" });
    defer allocator.free(lib_dir);
    try path_mod.ensureDirExists(lib_dir);

    // Create a real file
    const real_file = try std.fs.path.join(allocator, &.{ lib_dir, "libfoo.so.1.0" });
    defer allocator.free(real_file);
    {
        var f = try std.Io.Dir.createFileAbsolute(path_mod.currentIo(), real_file, .{});
        f.close(path_mod.currentIo());
    }

    // Create internal symlinks (valid)
    var dir = try path_mod.openExistingDir(lib_dir);
    defer dir.close(path_mod.currentIo());
    try dir.symLink(path_mod.currentIo(), "libfoo.so.1.0", "libfoo.so.1", .{});
    try dir.symLink(path_mod.currentIo(), "libfoo.so.1", "libfoo.so", .{});

    // Validation should pass
    try validateStorePayload(&test_env.ctx, store_root);
}

test "validateStorePayload rejects escaping symlink" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const allocator = test_env.ctx.allocator;

    // Create a mock store root
    const store_root = try std.fs.path.join(allocator, &.{ test_env.path, "store" });
    defer allocator.free(store_root);
    try path_mod.ensureDirExists(store_root);

    // Create a symlink that escapes
    var dir = try path_mod.openExistingDir(store_root);
    defer dir.close(path_mod.currentIo());
    try dir.symLink(path_mod.currentIo(), "/etc/passwd", "escape", .{});

    // Validation should fail
    const result = validateStorePayload(&test_env.ctx, store_root);
    try std.testing.expectError(PathSafetyError.EscapesBoundary, result);
}

test "validateStorePayload says why a payload cannot be read" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }
    const ctx = &test_env.ctx;
    const missing = try std.fs.path.join(ctx.allocator, &.{ test_env.path, "missing" });
    defer ctx.allocator.free(missing);
    try std.testing.expectError(PathSafetyError.FileSystem, validateStorePayload(ctx, missing));
    try errors.expectExplained(ctx, error.FileSystem, .{ .subject = "missing", .details = "FileNotFound" });
}
