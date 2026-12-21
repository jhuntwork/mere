const std = @import("std");
const repeat = @import("repeat.zig").repeat;
const store = @import("store.zig");
const mere = @import("mere.zig");
const errors = @import("errors.zig");
const path_mod = @import("path.zig");

const Std = errors.StandardErrors;
pub const PinError = Std.OutOfMemory || Std.FileSystem || Std.PermissionDenied || Std.InvalidInput || error{
    PinExists,
    PinNotFound,
    InvalidStorePath,
    StorePathNotFound,
};

pub const Info = struct {
    name: []const u8,
    store_path: []const u8,
    package_name: []const u8,
    package_version: []const u8,
    note: ?[]const u8,

    pub fn deinit(self: *Info, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        allocator.free(self.store_path);
        if (self.note) |n| {
            allocator.free(n);
        }
    }
};

pub const List = struct {
    allocator: std.mem.Allocator,
    pins: std.ArrayList(Info),

    pub fn init(allocator: std.mem.Allocator) List {
        return .{
            .allocator = allocator,
            .pins = .empty,
        };
    }

    pub fn deinit(self: *List) void {
        for (self.pins.items) |*pin| {
            pin.deinit(self.allocator);
        }
        self.pins.deinit(self.allocator);
    }
};

/// Create a user pin. The public operation acquires the process-wide store
/// lock before publishing the GC-root symlink.
pub fn create(
    ctx: *mere.Context,
    gc_roots_dir: []const u8,
    pin_name: []const u8,
    store_path: []const u8,
    note: ?[]const u8,
) PinError!void {
    ctx.acquireStoreLockForMutation() catch |err| return switch (err) {
        error.OutOfMemory => PinError.OutOfMemory,
        error.PermissionDenied => PinError.PermissionDenied,
        else => PinError.FileSystem,
    };
    defer ctx.releaseStoreLock();
    return createLocked(ctx, gc_roots_dir, pin_name, store_path, note);
}

fn createLocked(
    ctx: *mere.Context,
    gc_roots_dir: []const u8,
    pin_name: []const u8,
    store_path: []const u8,
    note: ?[]const u8,
) PinError!void {
    const allocator = ctx.allocator;
    const io = path_mod.currentIo();
    if (pin_name.len == 0 or pin_name.len > 255) {
        return PinError.InvalidInput;
    }
    for (pin_name) |c| {
        if (c == '/' or c == 0) {
            return PinError.InvalidInput;
        }
    }

    _ = store.parseStorePath(store_path) catch {
        return PinError.InvalidStorePath;
    };

    if (!store.storePathExists(store_path)) {
        return PinError.StorePathNotFound;
    }

    const pin_path = std.fs.path.join(allocator, &.{ gc_roots_dir, pin_name }) catch {
        return PinError.OutOfMemory;
    };
    defer allocator.free(pin_path);

    if (std.Io.Dir.accessAbsolute(io, pin_path, .{})) |_| {
        return PinError.PinExists;
    } else |err| {
        if (err != error.FileNotFound) {
            return switch (err) {
                error.AccessDenied => PinError.PermissionDenied,
                else => PinError.FileSystem,
            };
        }
    }

    path_mod.ensureDirExists(gc_roots_dir) catch |err| {
        return switch (err) {
            error.AccessDenied => PinError.PermissionDenied,
            else => PinError.FileSystem,
        };
    };

    var gc_roots_dir_handle = path_mod.openExistingDir(gc_roots_dir) catch |err| {
        return switch (err) {
            error.AccessDenied => PinError.PermissionDenied,
            else => PinError.FileSystem,
        };
    };
    defer gc_roots_dir_handle.close(io);

    gc_roots_dir_handle.symLink(io, store_path, pin_name, .{}) catch |err| {
        return switch (err) {
            error.AccessDenied => PinError.PermissionDenied,
            else => PinError.FileSystem,
        };
    };
    errdefer ctx.ignore(gc_roots_dir_handle.deleteFile(io, pin_name), "removing a pin whose note could not be written");

    if (note) |n| {
        const note_path = allocator.print("{s}.note", .{pin_path}) catch {
            return PinError.OutOfMemory;
        };
        defer allocator.free(note_path);

        var note_created = false;
        errdefer if (note_created) ctx.ignore(std.Io.Dir.deleteFileAbsolute(io, note_path), "removing a partial pin note");

        var file = std.Io.Dir.createFileAbsolute(io, note_path, .{}) catch |err| {
            return switch (err) {
                error.AccessDenied => PinError.PermissionDenied,
                else => PinError.FileSystem,
            };
        };
        note_created = true;
        defer file.close(io);

        file.writeStreamingAll(io, n) catch |err| {
            return switch (err) {
                error.AccessDenied => PinError.PermissionDenied,
                else => PinError.FileSystem,
            };
        };
    }
}

/// Remove a user pin. The public operation acquires the process-wide store
/// lock before removing the GC-root symlink.
pub fn remove(
    ctx: *mere.Context,
    gc_roots_dir: []const u8,
    pin_name: []const u8,
) PinError!void {
    ctx.acquireStoreLockForMutation() catch |err| return switch (err) {
        error.OutOfMemory => PinError.OutOfMemory,
        error.PermissionDenied => PinError.PermissionDenied,
        else => PinError.FileSystem,
    };
    defer ctx.releaseStoreLock();
    return removeLocked(ctx, gc_roots_dir, pin_name);
}

fn removeLocked(
    ctx: *mere.Context,
    gc_roots_dir: []const u8,
    pin_name: []const u8,
) PinError!void {
    const allocator = ctx.allocator;
    const io = path_mod.currentIo();
    const pin_path = std.fs.path.join(allocator, &.{ gc_roots_dir, pin_name }) catch {
        return PinError.OutOfMemory;
    };
    defer allocator.free(pin_path);

    var link_buf: [std.fs.max_path_bytes]u8 = undefined;
    _ = std.Io.Dir.readLinkAbsolute(io, pin_path, &link_buf) catch |err| {
        return switch (err) {
            error.FileNotFound => PinError.PinNotFound,
            error.NotLink => PinError.PinNotFound,
            else => PinError.FileSystem,
        };
    };

    var gc_roots_dir_handle = path_mod.openExistingDir(gc_roots_dir) catch |err| {
        return switch (err) {
            error.AccessDenied => PinError.PermissionDenied,
            else => PinError.FileSystem,
        };
    };
    defer gc_roots_dir_handle.close(io);

    gc_roots_dir_handle.deleteFile(io, pin_name) catch |err| {
        return switch (err) {
            error.AccessDenied => PinError.PermissionDenied,
            else => PinError.FileSystem,
        };
    };

    const note_path = allocator.print("{s}.note", .{pin_path}) catch {
        return;
    };
    defer allocator.free(note_path);

    ctx.ignore(deleteNote(note_path), "removing the note of a removed pin");
}

fn deleteNote(note_path: []const u8) !void {
    std.Io.Dir.deleteFileAbsolute(path_mod.currentIo(), note_path) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
}

pub fn get(
    allocator: std.mem.Allocator,
    gc_roots_dir: []const u8,
    pin_name: []const u8,
) PinError!Info {
    const io = path_mod.currentIo();
    const pin_path = std.fs.path.join(allocator, &.{ gc_roots_dir, pin_name }) catch {
        return PinError.OutOfMemory;
    };
    defer allocator.free(pin_path);

    var target_buf: [std.fs.max_path_bytes]u8 = undefined;
    const target_len = std.Io.Dir.readLinkAbsolute(io, pin_path, &target_buf) catch |err| {
        return switch (err) {
            error.FileNotFound => PinError.PinNotFound,
            error.NotLink => PinError.PinNotFound,
            error.AccessDenied => PinError.PermissionDenied,
            else => PinError.FileSystem,
        };
    };
    const target = target_buf[0..target_len];

    _ = store.parseStorePath(target) catch {
        return PinError.InvalidStorePath;
    };

    const name_copy = allocator.dupe(u8, pin_name) catch {
        return PinError.OutOfMemory;
    };
    errdefer allocator.free(name_copy);

    const target_copy = allocator.dupe(u8, target) catch {
        return PinError.OutOfMemory;
    };
    errdefer allocator.free(target_copy);

    const components_copy = store.parseStorePath(target_copy) catch unreachable;

    const note_path = allocator.print("{s}.note", .{pin_path}) catch {
        return PinError.OutOfMemory;
    };
    defer allocator.free(note_path);

    const note: ?[]const u8 = blk: {
        var file = std.Io.Dir.openFileAbsolute(io, note_path, .{}) catch |err| {
            if (err == error.FileNotFound) break :blk null;
            if (err == error.AccessDenied) break :blk null;
            return PinError.FileSystem;
        };
        defer file.close(io);

        const stat = file.stat(io) catch |err| {
            if (err == error.AccessDenied) break :blk null;
            return PinError.FileSystem;
        };

        if (stat.size > 1024 * 1024) {
            break :blk null;
        }

        const content = allocator.alloc(u8, @intCast(stat.size)) catch {
            break :blk null;
        };

        const bytes_read = file.readPositionalAll(io, content, 0) catch |err| {
            allocator.free(content);
            if (err == error.AccessDenied) break :blk null;
            return PinError.FileSystem;
        };

        if (bytes_read < content.len) {
            break :blk allocator.realloc(content, bytes_read) catch content[0..bytes_read];
        }

        break :blk content;
    };

    return Info{
        .name = name_copy,
        .store_path = target_copy,
        .package_name = components_copy.name,
        .package_version = components_copy.version,
        .note = note,
    };
}

pub fn list(
    allocator: std.mem.Allocator,
    gc_roots_dir: []const u8,
) PinError!List {
    const io = path_mod.currentIo();
    var result = List.init(allocator);
    errdefer result.deinit();

    var dir = std.Io.Dir.openDirAbsolute(io, gc_roots_dir, .{ .iterate = true }) catch |err| {
        return switch (err) {
            error.FileNotFound => result,
            error.AccessDenied => PinError.PermissionDenied,
            else => PinError.FileSystem,
        };
    };
    defer dir.close(io);

    var iter = dir.iterate();
    while (iter.next(io) catch {
        return PinError.FileSystem;
    }) |entry| {
        if (std.mem.endsWith(u8, entry.name, ".note")) {
            continue;
        }

        if (entry.kind != .sym_link) {
            continue;
        }

        if (std.mem.eql(u8, entry.name, "current") or
            std.mem.startsWith(u8, entry.name, "gen-"))
        {
            continue;
        }

        const pin_info = get(allocator, gc_roots_dir, entry.name) catch {
            continue;
        };

        result.pins.append(allocator, pin_info) catch {
            var mutable_pin = pin_info;
            mutable_pin.deinit(allocator);
            return PinError.OutOfMemory;
        };
    }

    return result;
}

pub fn forPackage(
    allocator: std.mem.Allocator,
    gc_roots_dir: []const u8,
    package_name: []const u8,
) PinError!?[]const u8 {
    var pins = try list(allocator, gc_roots_dir);
    defer pins.deinit();

    for (pins.pins.items) |pin| {
        if (std.mem.eql(u8, pin.package_name, package_name)) {
            return allocator.dupe(u8, pin.store_path) catch {
                return PinError.OutOfMemory;
            };
        }
    }

    return null;
}

pub fn defaultName(store_path: []const u8) PinError![]const u8 {
    const components = store.parseStorePath(store_path) catch {
        return PinError.InvalidStorePath;
    };
    return components.name;
}

// Tests

test "create and remove work correctly" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const allocator = test_env.ctx.allocator;

    // Create gc-roots directory
    const gc_roots = try std.fs.path.join(allocator, &.{ test_env.path, "gc-roots" });
    defer allocator.free(gc_roots);

    // Create a fake store path
    const hash = repeat("a", 64);
    const store_path = try std.fs.path.join(allocator, &.{ test_env.path, "mere", "store", hash ++ "-test-pkg-1.0" });
    defer allocator.free(store_path);
    try path_mod.ensureDirExists(store_path);

    // Create a pin
    try create(&test_env.ctx, gc_roots, "my-pin", store_path, "Test pin note");

    // Verify pin exists
    const pin_info = try get(allocator, gc_roots, "my-pin");
    defer {
        var mutable = pin_info;
        mutable.deinit(allocator);
    }

    try std.testing.expectEqualStrings("my-pin", pin_info.name);
    try std.testing.expectEqualStrings(store_path, pin_info.store_path);
    try std.testing.expectEqualStrings("test-pkg", pin_info.package_name);
    try std.testing.expectEqualStrings("1.0", pin_info.package_version);
    try std.testing.expect(pin_info.note != null);
    try std.testing.expectEqualStrings("Test pin note", pin_info.note.?);

    // Remove the pin
    try remove(&test_env.ctx, gc_roots, "my-pin");

    // Verify pin is gone
    try std.testing.expectError(PinError.PinNotFound, get(allocator, gc_roots, "my-pin"));
}

// Spec #22: Duplicate pin name is an error
test "create rejects duplicate pins" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const allocator = test_env.ctx.allocator;

    const gc_roots = try std.fs.path.join(allocator, &.{ test_env.path, "gc-roots" });
    defer allocator.free(gc_roots);

    const hash = repeat("b", 64);
    const store_path = try std.fs.path.join(allocator, &.{ test_env.path, "mere", "store", hash ++ "-foo-2.0" });
    defer allocator.free(store_path);
    try path_mod.ensureDirExists(store_path);

    // Create first pin
    try create(&test_env.ctx, gc_roots, "foo", store_path, null);

    // Try to create duplicate
    try std.testing.expectError(PinError.PinExists, create(&test_env.ctx, gc_roots, "foo", store_path, null));
}

// Spec #22: Pin target must be a valid store path
test "createPin validates store path" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const allocator = test_env.ctx.allocator;

    const gc_roots = try std.fs.path.join(allocator, &.{ test_env.path, "gc-roots" });
    defer allocator.free(gc_roots);

    // Invalid store path format
    try std.testing.expectError(PinError.InvalidStorePath, create(&test_env.ctx, gc_roots, "bad", "/some/random/path", null));

    // Valid format but doesn't exist
    const hash = repeat("c", 64);
    const nonexistent = try std.fs.path.join(allocator, &.{ test_env.path, "mere", "store", hash ++ "-nonexistent-1.0" });
    defer allocator.free(nonexistent);
    try std.testing.expectError(PinError.StorePathNotFound, create(&test_env.ctx, gc_roots, "bad", nonexistent, null));
}

// Spec #22: Pin name must be a valid filename
test "createPin validates pin name" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const allocator = test_env.ctx.allocator;

    const gc_roots = try std.fs.path.join(allocator, &.{ test_env.path, "gc-roots" });
    defer allocator.free(gc_roots);

    const hash = repeat("d", 64);
    const store_path = try std.fs.path.join(allocator, &.{ test_env.path, "mere", "store", hash ++ "-pkg-1.0" });
    defer allocator.free(store_path);
    try path_mod.ensureDirExists(store_path);

    // Empty name
    try std.testing.expectError(PinError.InvalidInput, create(&test_env.ctx, gc_roots, "", store_path, null));

    // Name with slash
    try std.testing.expectError(PinError.InvalidInput, create(&test_env.ctx, gc_roots, "bad/name", store_path, null));
}

test "createPin rolls back symlink when note creation fails" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const allocator = test_env.ctx.allocator;
    const gc_roots = try std.fs.path.join(allocator, &.{ test_env.path, "gc-roots" });
    defer allocator.free(gc_roots);
    try path_mod.ensureDirExists(gc_roots);

    const hash = repeat("a", 64);
    const store_path = try std.fs.path.join(allocator, &.{ test_env.path, "mere", "store", hash ++ "-test-pkg-1.0" });
    defer allocator.free(store_path);
    try path_mod.ensureDirExists(store_path);

    // Force note creation failure after symlink creation by pre-creating <pin>.note as a directory.
    const blocking_note_dir = try std.fs.path.join(allocator, &.{ gc_roots, "rollback-pin.note" });
    defer allocator.free(blocking_note_dir);
    try path_mod.ensureDirExists(blocking_note_dir);

    try std.testing.expectError(
        PinError.FileSystem,
        create(&test_env.ctx, gc_roots, "rollback-pin", store_path, "note text"),
    );

    // Pin symlink must not remain after note failure.
    try std.testing.expectError(PinError.PinNotFound, get(allocator, gc_roots, "rollback-pin"));
}

// Spec #22: List all pins
test "listPins returns all user pins" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const allocator = test_env.ctx.allocator;

    const gc_roots = try std.fs.path.join(allocator, &.{ test_env.path, "gc-roots" });
    defer allocator.free(gc_roots);

    // Create multiple store paths and pins
    const hash1 = repeat("e", 64);
    const store1 = try std.fs.path.join(allocator, &.{ test_env.path, "mere", "store", hash1 ++ "-pkg1-1.0" });
    defer allocator.free(store1);
    try path_mod.ensureDirExists(store1);

    const hash2 = repeat("f", 64);
    const store2 = try std.fs.path.join(allocator, &.{ test_env.path, "mere", "store", hash2 ++ "-pkg2-2.0" });
    defer allocator.free(store2);
    try path_mod.ensureDirExists(store2);

    try create(&test_env.ctx, gc_roots, "pin1", store1, null);
    try create(&test_env.ctx, gc_roots, "pin2", store2, "Note for pin2");

    // List pins
    var pins = try list(allocator, gc_roots);
    defer pins.deinit();

    try std.testing.expectEqual(@as(usize, 2), pins.pins.items.len);
}

test "listPins skips system roots" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const allocator = test_env.ctx.allocator;

    const gc_roots = try std.fs.path.join(allocator, &.{ test_env.path, "gc-roots" });
    defer allocator.free(gc_roots);
    try path_mod.ensureDirExists(gc_roots);

    // Create system-managed roots (should be skipped)
    const current_path = try std.fs.path.join(allocator, &.{ gc_roots, "current" });
    defer allocator.free(current_path);
    {
        var dir = try path_mod.openExistingDir(gc_roots);
        defer dir.close(path_mod.currentIo());
        dir.symLink(path_mod.currentIo(), "/mere/profiles/system/current", "current", .{}) catch {};
    }

    const gen1_path = try std.fs.path.join(allocator, &.{ gc_roots, "gen-1" });
    defer allocator.free(gen1_path);
    {
        var dir = try path_mod.openExistingDir(gc_roots);
        defer dir.close(path_mod.currentIo());
        dir.symLink(path_mod.currentIo(), "/mere/profiles/system/gen-1", "gen-1", .{}) catch {};
    }

    // Create a user pin
    const hash = repeat("0", 64);
    const store_path = try std.fs.path.join(allocator, &.{ test_env.path, "mere", "store", hash ++ "-user-pkg-1.0" });
    defer allocator.free(store_path);
    try path_mod.ensureDirExists(store_path);

    try create(&test_env.ctx, gc_roots, "user-pin", store_path, null);

    // List pins - should only see the user pin
    var pins = try list(allocator, gc_roots);
    defer pins.deinit();

    try std.testing.expectEqual(@as(usize, 1), pins.pins.items.len);
    try std.testing.expectEqualStrings("user-pin", pins.pins.items[0].name);
}

// Spec #22: Pin matching by package name for resolver integration
test "getPinForPackage finds pin by package name" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const allocator = test_env.ctx.allocator;

    const gc_roots = try std.fs.path.join(allocator, &.{ test_env.path, "gc-roots" });
    defer allocator.free(gc_roots);

    const hash = repeat("1", 64);
    const store_path = try std.fs.path.join(allocator, &.{ test_env.path, "mere", "store", hash ++ "-my-app-3.0" });
    defer allocator.free(store_path);
    try path_mod.ensureDirExists(store_path);

    // Pin with custom name
    try create(&test_env.ctx, gc_roots, "stable-app", store_path, null);

    // Find by package name (not pin name)
    const pinned_path = try forPackage(allocator, gc_roots, "my-app");
    defer if (pinned_path) |p| allocator.free(p);

    try std.testing.expect(pinned_path != null);
    try std.testing.expectEqualStrings(store_path, pinned_path.?);

    // Non-existent package
    const no_pin = try forPackage(allocator, gc_roots, "other-pkg");
    try std.testing.expect(no_pin == null);
}

test "getDefaultPinName extracts package name" {
    const hash = repeat("2", 64);
    const path = "/mere/store/" ++ hash ++ "-my-package-1.2.3";
    const name = try defaultName(path);
    try std.testing.expectEqualStrings("my-package", name);
}
