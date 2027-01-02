/// Materialize provider-native service configuration from package metadata.
///
/// This is deliberately separate from profile projection: a profile is a
/// symlink view of package contents, while the init system consumes a
/// system-wide service tree. The package metadata is the boundary between the
/// two concerns.
const std = @import("std");
const repeat = @import("repeat.zig").repeat;
const generation = @import("generation.zig");
const meta = @import("meta.zig");
const mere = @import("mere.zig");
const path = @import("path.zig");
const dinit = @import("dinit.zig");
const fault_injection = @import("fault_injection.zig");

pub const ReconcileError = error{
    OutOfMemory,
    FileSystem,
    PermissionDenied,
    InvalidInput,
    DuplicateService,
};

/// A prepared replacement for the package-owned dinit service tree.
/// The replacement is not visible to dinit until `commit` is called.
pub const StagedDinit = struct {
    allocator: std.mem.Allocator,
    service_root: []const u8,
    stage_root: []const u8,
    backup_root: ?[]const u8 = null,
    had_old_tree: bool = false,
    committed: bool = false,

    pub fn commit(self: *StagedDinit, ctx: *mere.Context) ReconcileError!void {
        const io = path.currentIo();
        const backup_root = self.allocator.print("{s}.mere-old", .{self.service_root}) catch
            return error.OutOfMemory;

        // An unresolved backup belongs to an earlier failed publication. Do
        // not delete it while retrying, because it may be the only copy of
        // the previously active service tree.
        if (std.Io.Dir.accessAbsolute(io, backup_root, .{})) |_| {
            defer self.allocator.free(backup_root);
            return ctx.fail(error.FileSystem, backup_root, "an earlier activation left this copy of the service tree, which may be the only one");
        } else |err| switch (err) {
            error.FileNotFound => {},
            else => {
                defer self.allocator.free(backup_root);
                return fsFailure(ctx, err, backup_root, "check for an earlier copy of the service tree");
            },
        }

        var old_exists = false;
        if (std.Io.Dir.accessAbsolute(io, self.service_root, .{})) |_| {
            old_exists = true;
        } else |err| if (err != error.FileNotFound) {
            defer self.allocator.free(backup_root);
            return fsFailure(ctx, err, self.service_root, "check for a service tree");
        }
        if (old_exists) {
            std.Io.Dir.renameAbsolute(self.service_root, backup_root, io) catch |err| {
                self.allocator.free(backup_root);
                return fsFailure(ctx, err, self.service_root, "set aside the service tree");
            };
            // Record ownership before attempting the second rename. If that
            // rename fails and restoration also fails, discard must preserve
            // this backup for a later repair or retry.
            self.backup_root = backup_root;
            self.had_old_tree = true;
        } else {
            self.allocator.free(backup_root);
        }

        std.Io.Dir.renameAbsolute(self.stage_root, self.service_root, io) catch |err| {
            if (old_exists) {
                // When this fails, backup_root stays owned by this object, so
                // the caller's cleanup leaves the tree there on disk.
                restoreTree(backup_root, self.service_root) catch |restore_err|
                    return ctx.failFmt(fsError(err), self.service_root, "failed to publish the service tree ({s}), and to put the earlier one back from {s} ({s})", .{ @errorName(err), backup_root, @errorName(restore_err) });
                self.allocator.free(backup_root);
                self.backup_root = null;
                self.had_old_tree = false;
            }
            return fsFailure(ctx, err, self.service_root, "publish the service tree");
        };
        self.committed = true;
    }

    /// Restore the service tree that was visible before `commit`.
    /// This is used only before the generation pointer commit point.
    pub fn rollback(self: *StagedDinit, ctx: *mere.Context) ReconcileError!void {
        if (!self.committed) {
            if (self.backup_root) |backup| {
                path.deleteTreeAbsolute(self.service_root) catch |err| switch (err) {
                    error.FileNotFound => {},
                    else => return fsFailure(ctx, err, self.service_root, "remove the new service tree"),
                };
                std.Io.Dir.renameAbsolute(backup, self.service_root, path.currentIo()) catch |err| {
                    return fsFailure(ctx, err, backup, "restore the service tree from its copy");
                };
                self.allocator.free(backup);
                self.backup_root = null;
                self.had_old_tree = false;
            }
            return;
        }
        path.deleteTreeAbsolute(self.service_root) catch |err| switch (err) {
            error.FileNotFound => {},
            else => return fsFailure(ctx, err, self.service_root, "remove the new service tree"),
        };
        if (self.had_old_tree) {
            const backup = self.backup_root orelse return ctx.fail(error.FileSystem, self.service_root, "the earlier service tree has no copy to restore");
            std.Io.Dir.renameAbsolute(backup, self.service_root, path.currentIo()) catch |err| {
                return fsFailure(ctx, err, backup, "restore the service tree from its copy");
            };
            self.allocator.free(backup);
            self.backup_root = null;
        }
        self.committed = false;
        self.had_old_tree = false;
    }

    /// Remove the retained old tree after the generation pointer commits.
    /// A failure leaves the backup in place so repair can restore it later.
    pub fn finalize(self: *StagedDinit, ctx: *mere.Context) ReconcileError!void {
        if (!self.committed) return;
        if (self.backup_root) |backup| {
            path.deleteTreeAbsolute(backup) catch |err| switch (err) {
                error.FileNotFound => {},
                else => return fsFailure(ctx, err, backup, "remove the copy of the earlier service tree"),
            };
            self.allocator.free(backup);
            self.backup_root = null;
        }
    }

    pub fn discard(self: *StagedDinit, ctx: *mere.Context) void {
        if (!self.committed) {
            ctx.ignore(path.deleteTreeAbsolute(self.stage_root), "removing an uncommitted dinit service stage");
            if (self.backup_root) |backup| {
                // Preserve an unresolved backup on disk, but release its
                // path allocation so a later repair can find the tree.
                self.allocator.free(backup);
            }
        } else if (self.backup_root) |backup| {
            // Preserve an unresolved backup on disk, but release its path
            // allocation. A later repair can discover the retained tree.
            self.allocator.free(backup);
        }
        self.allocator.free(self.service_root);
        self.allocator.free(self.stage_root);
        self.* = undefined;
    }
};

/// Remove a retained replacement backup after the generation pointer has
/// selected this generation. Refuse to delete the backup if the replacement
/// tree is absent, because the backup may be the only recoverable tree.
pub fn finalizeDinitBackup(ctx: *mere.Context, generation_root: []const u8) ReconcileError!void {
    const allocator = ctx.allocator;
    const service_root = std.fs.path.join(allocator, &.{ generation_root, "usr", "share", "dinit.d" }) catch {
        return error.OutOfMemory;
    };
    defer allocator.free(service_root);
    const backup_root = allocator.print("{s}.mere-old", .{service_root}) catch {
        return error.OutOfMemory;
    };
    defer allocator.free(backup_root);

    if (std.Io.Dir.accessAbsolute(path.currentIo(), backup_root, .{})) |_| {
        if (std.Io.Dir.accessAbsolute(path.currentIo(), service_root, .{})) |_| {} else |err| {
            return fsFailure(ctx, err, service_root, "find the service tree that replaced an earlier copy");
        }
        path.deleteTreeAbsolute(backup_root) catch |err| switch (err) {
            error.FileNotFound => {},
            else => return fsFailure(ctx, err, backup_root, "remove the copy of the earlier service tree"),
        };
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => return fsFailure(ctx, err, backup_root, "check for an earlier copy of the service tree"),
    }
}

///
/// Package-owned files live below `<generation>/usr/share/dinit.d` so the
/// complete tree becomes visible with the generation switch. Administrator
/// overrides under `<root>/etc/dinit.d` remain untouched.
pub fn stageDinit(
    ctx: *mere.Context,
    generation_root: []const u8,
    packages: []const generation.PackageEntry,
    previous_packages: []const generation.PackageEntry,
) ReconcileError!StagedDinit {
    _ = previous_packages;
    const allocator = ctx.allocator;
    const service_root = std.fs.path.join(allocator, &.{ generation_root, "usr", "share", "dinit.d" }) catch
        return error.OutOfMemory;
    errdefer allocator.free(service_root);
    const stage_root = allocator.print("{s}.mere-new", .{service_root}) catch return error.OutOfMemory;
    errdefer allocator.free(stage_root);

    path.deleteTreeAbsolute(stage_root) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return fsFailure(ctx, err, stage_root, "remove an unfinished service tree"),
    };
    path.ensureDirExists(stage_root) catch |err| return fsFailure(ctx, err, stage_root, "create the service tree");

    var target_names = std.StringHashMap(void).init(allocator);
    defer freeNames(allocator, &target_names);
    try collectNames(ctx, packages, &target_names);

    if (target_names.contains("mere-essential") or target_names.contains("mere-essential.d"))
        return ctx.fail(error.DuplicateService, "mere-essential", "service name reserved for the required boot bundle");

    // The complete package-owned tree is built off to the side. This avoids
    // exposing a partially updated service set to dinit.
    for (packages) |pkg| {
        var package_meta = meta.readFile(ctx, pkg.store_path) catch |err| return metadataFailure(ctx, err, pkg.store_path);
        defer package_meta.deinit();
        for (package_meta.services.items) |service| {
            try writeDinitService(ctx, stage_root, &service, &target_names);
        }
    }

    try writeEssentialBundle(ctx, stage_root, packages);
    return .{ .allocator = allocator, .service_root = service_root, .stage_root = stage_root };
}

/// Prepare and immediately commit a dinit service tree. Install/profile code
/// should stage into the target generation and commit before activating it.
pub fn reconcileDinit(
    ctx: *mere.Context,
    packages: []const generation.PackageEntry,
    previous_packages: []const generation.PackageEntry,
) ReconcileError!void {
    var staged = try stageDinit(ctx, ctx.root_path, packages, previous_packages);
    staged.commit(ctx) catch |err| {
        staged.discard(ctx);
        return err;
    };
    staged.finalize(ctx) catch |err| {
        staged.discard(ctx);
        return err;
    };
    staged.discard(ctx);
}

fn collectNames(
    ctx: *mere.Context,
    packages: []const generation.PackageEntry,
    names: *std.StringHashMap(void),
) ReconcileError!void {
    const allocator = ctx.allocator;
    for (packages) |pkg| {
        var package_meta = meta.readFile(ctx, pkg.store_path) catch |err| return metadataFailure(ctx, err, pkg.store_path);
        defer package_meta.deinit();
        for (package_meta.services.items) |service| {
            if (!validServiceName(service.name)) return ctx.failFmt(error.InvalidInput, pkg.store_path, "\"{s}\" cannot be the name of a service", .{service.name});
            if (names.contains(service.name)) return ctx.failFmt(error.DuplicateService, pkg.store_path, "the service {s} is already defined by a package in this generation", .{service.name});
            const owned_name = allocator.dupe(u8, service.name) catch return error.OutOfMemory;
            names.put(owned_name, {}) catch {
                allocator.free(owned_name);
                return error.OutOfMemory;
            };
        }
    }
}

fn writeEssentialBundle(ctx: *mere.Context, root: []const u8, packages: []const generation.PackageEntry) ReconcileError!void {
    const allocator = ctx.allocator;
    var names: std.ArrayList([]const u8) = .empty;
    defer {
        for (names.items) |name| allocator.free(name);
        names.deinit(allocator);
    }
    for (packages) |pkg| {
        var data = meta.readFile(ctx, pkg.store_path) catch |err| return metadataFailure(ctx, err, pkg.store_path);
        defer data.deinit();
        for (data.services.items) |service| {
            if (service.essential) {
                const owned = try allocator.dupe(u8, service.name);
                names.append(allocator, owned) catch |err| {
                    allocator.free(owned);
                    return err;
                };
            }
        }
    }
    std.mem.sort([]const u8, names.items, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lessThan);
    var content: std.ArrayList(u8) = .empty;
    defer content.deinit(allocator);
    try content.appendSlice(allocator, "type = internal\n# mere: essential = true\n");
    for (names.items) |name| {
        try content.appendSlice(allocator, "depends-on = ");
        try content.appendSlice(allocator, name);
        try content.append(allocator, '\n');
    }
    const file_path = try std.fs.path.join(allocator, &.{ root, "mere-essential" });
    defer allocator.free(file_path);
    var file = std.Io.Dir.createFileAbsolute(path.currentIo(), file_path, .{}) catch |err| return fsFailure(ctx, err, file_path, "create the required boot bundle");
    defer file.close(path.currentIo());
    file.writeStreamingAll(path.currentIo(), content.items) catch |err| return fsFailure(ctx, err, file_path, "write the required boot bundle");
    const directory = try std.fs.path.join(allocator, &.{ root, "mere-essential.d" });
    defer allocator.free(directory);
    path.ensureDirExists(directory) catch |err| return fsFailure(ctx, err, directory, "create the directory");
    var dir = std.Io.Dir.openDirAbsolute(path.currentIo(), directory, .{}) catch |err| return fsFailure(ctx, err, directory, "open the directory");
    defer dir.close(path.currentIo());
    dir.symLink(path.currentIo(), "../mere-essential", "mere-essential", .{}) catch |err| return fsFailure(ctx, err, directory, "link the required boot bundle into the directory");
}

/// Write one service file. `installed` holds the names of all services in the
/// generation.
fn writeDinitService(
    ctx: *mere.Context,
    service_root: []const u8,
    service: *const meta.Service,
    installed: *const std.StringHashMap(void),
) ReconcileError!void {
    const allocator = ctx.allocator;
    const io = path.currentIo();
    const file_path = std.fs.path.join(allocator, &.{ service_root, service.name }) catch return error.OutOfMemory;
    defer allocator.free(file_path);
    const temp_path = allocator.print("{s}.mere-new", .{file_path}) catch return error.OutOfMemory;
    defer allocator.free(temp_path);

    var content: std.ArrayList(u8) = .empty;
    defer content.deinit(allocator);

    const type_line = switch (service.service_type) {
        .daemon => "type = process\n",
        .oneshot => "type = scripted\n",
    };
    content.appendSlice(allocator, type_line) catch return error.OutOfMemory;

    switch (service.service_type) {
        .daemon => {
            try appendCommand(ctx, &content, service.name, "command = ", service.command.items);
            if (service.ready_notification) |readiness| try dinit.appendReadiness(allocator, &content, readiness);
        },
        .oneshot => {
            try appendCommand(ctx, &content, service.name, "command = ", service.up.items);
            try appendCommand(ctx, &content, service.name, "stop-command = ", service.down.items);
        },
    }

    try dinit.appendLogSetting(allocator, &content, service.name, service.log);

    for (service.depends_on.items) |dependency| {
        const line = allocator.print("depends-on = {s}\n", .{dependency}) catch return error.OutOfMemory;
        defer allocator.free(line);
        content.appendSlice(allocator, line) catch return error.OutOfMemory;
    }

    for (service.waits_for.items) |dependency| {
        // dinit refuses to load a service that waits for one it cannot find,
        // and with it the boot service that enables it. `after` keeps the
        // order if the other service starts, and may name one that is absent.
        // An instance such as getty@tty1 is there when its template is.
        const found = installed.contains(dependency) or installed.contains(dinit.definitionName(dependency));
        const relation = if (found) "waits-for" else "after";
        const line = allocator.print("{s} = {s}\n", .{ relation, dependency }) catch return error.OutOfMemory;
        defer allocator.free(line);
        content.appendSlice(allocator, line) catch return error.OutOfMemory;
    }

    if (service.essential) content.appendSlice(allocator, "# mere: essential = true\n") catch return error.OutOfMemory;

    var file = std.Io.Dir.createFileAbsolute(io, temp_path, .{}) catch |err| return fsFailure(ctx, err, temp_path, "create the service file");
    file.writeStreamingAll(io, content.items) catch |err| {
        file.close(io);
        ctx.ignore(std.Io.Dir.deleteFileAbsolute(io, temp_path), "removing a partial dinit service file");
        return fsFailure(ctx, err, temp_path, "write the service file");
    };
    file.close(io);

    std.Io.Dir.renameAbsolute(temp_path, file_path, io) catch |err| {
        ctx.ignore(std.Io.Dir.deleteFileAbsolute(io, temp_path), "removing a partial dinit service file");
        return fsFailure(ctx, err, file_path, "publish the service file");
    };
}

/// Write a dinit command setting with each argument kept as one word.
///
/// dinit splits a command line on whitespace, and gives `"`, `\`, `#` and `$`
/// special meaning (dinit-service(5)). An argument is written as it is when it
/// holds none of those, so ordinary service files do not change. Any other
/// argument is double-quoted, with `"` and `\` escaped and `$` doubled so that
/// it is not treated as a variable. A newline would start a new setting, so it
/// is refused.
fn appendCommand(
    ctx: *mere.Context,
    content: *std.ArrayList(u8),
    service_name: []const u8,
    prefix: []const u8,
    args: []const []const u8,
) ReconcileError!void {
    if (args.len == 0) return;
    const allocator = ctx.allocator;
    content.appendSlice(allocator, prefix) catch return error.OutOfMemory;
    for (args, 0..) |arg, index| {
        if (index > 0) content.append(allocator, ' ') catch return error.OutOfMemory;
        for (arg) |byte| {
            if (byte == '\n' or byte == '\r' or byte == 0) {
                return ctx.failFmt(
                    error.InvalidInput,
                    service_name,
                    "argument {d} of '{s}' contains a newline, carriage return or NUL byte, which a dinit service file cannot hold",
                    .{ index + 1, std.mem.trim(u8, prefix, " =") },
                );
            }
        }
        if (isPlainWord(arg)) {
            content.appendSlice(allocator, arg) catch return error.OutOfMemory;
            continue;
        }
        content.append(allocator, '"') catch return error.OutOfMemory;
        for (arg) |byte| {
            switch (byte) {
                '"', '\\' => content.appendSlice(allocator, &.{ '\\', byte }) catch return error.OutOfMemory,
                '$' => content.appendSlice(allocator, "$$") catch return error.OutOfMemory,
                else => content.append(allocator, byte) catch return error.OutOfMemory,
            }
        }
        content.append(allocator, '"') catch return error.OutOfMemory;
    }
    content.append(allocator, '\n') catch return error.OutOfMemory;
}

/// Whether dinit reads `arg` back as the same single word without quoting:
/// no whitespace or control byte, and none of the characters `"`, `\`, `#`
/// and `$` that dinit treats specially.
fn isPlainWord(arg: []const u8) bool {
    if (arg.len == 0) return false;
    for (arg) |byte| {
        if (byte <= ' ' or byte == 0x7f) return false;
        switch (byte) {
            '"', '\\', '#', '$' => return false,
            else => {},
        }
    }
    return true;
}

fn validServiceName(name: []const u8) bool {
    if (name.len == 0 or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return false;
    for (name) |byte| {
        if (byte == '/' or byte == '\\' or byte == 0) return false;
    }
    return true;
}

fn freeNames(allocator: std.mem.Allocator, names: *std.StringHashMap(void)) void {
    var it = names.keyIterator();
    while (it.next()) |name| allocator.free(name.*);
    names.deinit();
}

/// Put a service tree that was set aside back in place.
fn restoreTree(backup_root: []const u8, service_root: []const u8) !void {
    try fault_injection.hit(.service_tree_before_restore);
    try std.Io.Dir.renameAbsolute(backup_root, service_root, path.currentIo());
}

fn fsError(err: anyerror) ReconcileError {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.AccessDenied, error.PermissionDenied => error.PermissionDenied,
        else => error.FileSystem,
    };
}

/// The ReconcileError for a failed file operation on `subject`, recording
/// what was being done and why it failed.
fn fsFailure(ctx: *mere.Context, err: anyerror, subject: []const u8, comptime doing: []const u8) ReconcileError {
    if (err == error.OutOfMemory) return error.OutOfMemory;
    return ctx.failFmt(fsError(err), subject, "failed to " ++ doing ++ " ({s})", .{@errorName(err)});
}

/// The ReconcileError for package metadata that could not be read, keeping
/// the record of why.
fn metadataFailure(ctx: *mere.Context, err: meta.MetaError, store_path: []const u8) ReconcileError {
    return ctx.remapOrFail(err, @as(ReconcileError, switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.PermissionDenied => error.PermissionDenied,
        error.InvalidInput, error.ParseError => error.InvalidInput,
        error.FileSystem => error.FileSystem,
    }), store_path, "failed to read the package metadata");
}

test "reconcileDinit materializes metadata and removes stale services" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const allocator = test_env.ctx.allocator;
    const store_root = try std.fs.path.join(allocator, &.{ test_env.path, "store" });
    defer allocator.free(store_root);
    try path.ensureDirExists(store_root);

    const old_pkg = try std.fs.path.join(allocator, &.{ store_root, "old" });
    defer allocator.free(old_pkg);
    const new_pkg = try std.fs.path.join(allocator, &.{ store_root, "new" });
    defer allocator.free(new_pkg);
    try path.ensureDirExists(old_pkg);
    try path.ensureDirExists(new_pkg);

    var old_meta = meta.Data.init(allocator);
    defer old_meta.deinit();
    var old_service = meta.Service.init(allocator);
    old_service.name = try allocator.dupe(u8, "old-service");
    old_service.service_type = .daemon;
    try old_service.command.append(allocator, try allocator.dupe(u8, "/bin/old"));
    try old_meta.services.append(allocator, old_service);
    try meta.writeFile(&test_env.ctx, old_pkg, &old_meta);

    var new_meta = meta.Data.init(allocator);
    defer new_meta.deinit();
    var new_service = meta.Service.init(allocator);
    new_service.name = try allocator.dupe(u8, "new-service");
    new_service.service_type = .oneshot;
    new_service.essential = true;
    try new_service.up.append(allocator, try allocator.dupe(u8, "/bin/new"));
    try new_meta.services.append(allocator, new_service);
    try meta.writeFile(&test_env.ctx, new_pkg, &new_meta);

    const old_hash = try allocator.dupe(u8, "old-hash");
    defer allocator.free(old_hash);
    const new_hash = try allocator.dupe(u8, "new-hash");
    defer allocator.free(new_hash);
    const old_entry = generation.PackageEntry{
        .name = "old",
        .version = "1",
        .release = 1,
        .arch = "any",
        .store_path = old_pkg,
        .content_hash = old_hash,
    };
    const new_entry = generation.PackageEntry{
        .name = "new",
        .version = "1",
        .release = 1,
        .arch = "any",
        .store_path = new_pkg,
        .content_hash = new_hash,
    };

    try reconcileDinit(&test_env.ctx, &.{new_entry}, &.{old_entry});

    const service_root = try std.fs.path.join(allocator, &.{ test_env.path, "usr", "share", "dinit.d" });
    defer allocator.free(service_root);
    const old_path = try std.fs.path.join(allocator, &.{ service_root, "old-service" });
    defer allocator.free(old_path);
    const new_path = try std.fs.path.join(allocator, &.{ service_root, "new-service" });
    defer allocator.free(new_path);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.accessAbsolute(path.currentIo(), old_path, .{}));
    try std.Io.Dir.accessAbsolute(path.currentIo(), new_path, .{});

    const content = try std.Io.Dir.cwd().readFileAlloc(path.currentIo(), new_path, allocator, .limited(4096));
    defer allocator.free(content);
    try std.testing.expect(std.mem.startsWith(u8, content, "type = scripted\ncommand = /bin/new\n"));
    const bundle = try std.fs.path.join(allocator, &.{ service_root, "mere-essential" });
    defer allocator.free(bundle);
    const required = try std.Io.Dir.cwd().readFileAlloc(path.currentIo(), bundle, allocator, .limited(4096));
    defer allocator.free(required);
    try std.testing.expect(std.mem.indexOf(u8, required, "depends-on = new-service\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, required, "old-service") == null);
    try reconcileDinit(&test_env.ctx, &.{}, &.{new_entry});
    const empty = try std.Io.Dir.cwd().readFileAlloc(path.currentIo(), bundle, allocator, .limited(4096));
    defer allocator.free(empty);
    try std.testing.expect(std.mem.indexOf(u8, empty, "depends-on") == null);
}

test "a service's log target becomes dinit settings for daemons and oneshots" {
    const th = @import("test_helpers.zig");
    var env = try th.createTestEnv();
    defer {
        env.cleanup();
        std.testing.allocator.destroy(env);
    }
    const allocator = env.ctx.allocator;
    var installed = std.StringHashMap(void).init(allocator);
    defer installed.deinit();

    for ([_]struct { target: meta.LogTarget, setting: []const u8 }{
        .{ .target = .file, .setting = "logfile = /var/log/worker.log\n" },
        .{ .target = .buffer, .setting = "log-type = buffer\n" },
        .{ .target = .console, .setting = "options = shares-console\n" },
        .{ .target = .none, .setting = "" },
    }) |case| {
        for ([_]meta.ServiceType{ .daemon, .oneshot }) |service_type| {
            var service = meta.Service.init(allocator);
            defer service.deinit(allocator);
            service.name = try allocator.dupe(u8, "worker");
            service.service_type = service_type;
            service.log = case.target;
            const command = if (service_type == .daemon) &service.command else &service.up;
            try command.append(allocator, try allocator.dupe(u8, "/bin/worker"));
            try service.depends_on.append(allocator, try allocator.dupe(u8, "sysinit"));
            try writeDinitService(&env.ctx, env.path, &service, &installed);

            const file = try std.fs.path.join(allocator, &.{ env.path, "worker" });
            defer allocator.free(file);
            const content = try std.Io.Dir.cwd().readFileAlloc(path.currentIo(), file, allocator, .limited(4096));
            defer allocator.free(content);
            const expected = try allocator.print("type = {s}\ncommand = /bin/worker\n{s}depends-on = sysinit\n", .{
                if (service_type == .daemon) "process" else "scripted", case.setting,
            });
            defer allocator.free(expected);
            try std.testing.expectEqualStrings(expected, content);
        }
    }
}

test "a service waits for an installed service and only follows an absent one" {
    const th = @import("test_helpers.zig");
    var env = try th.createTestEnv();
    defer {
        env.cleanup();
        std.testing.allocator.destroy(env);
    }
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const allocator = env.ctx.allocator;

    const network = try writeEssentialFixture(&env.ctx, a, env.path, "network", false);
    const dir = try std.fs.path.join(a, &.{ env.path, "ntpd" });
    try path.ensureDirExists(dir);
    var data = meta.Data.init(allocator);
    defer data.deinit();
    var service = meta.Service.init(allocator);
    service.name = try allocator.dupe(u8, "ntpd");
    service.log = .none;
    try service.command.append(allocator, try allocator.dupe(u8, "/bin/ntpd"));
    try service.waits_for.append(allocator, try allocator.dupe(u8, "network"));
    try data.services.append(allocator, service);
    try meta.writeFile(&env.ctx, dir, &data);
    const ntpd = generation.PackageEntry{ .name = "ntpd", .version = "1", .release = 1, .arch = "any", .store_path = dir, .content_hash = repeat("1", 64) };
    const file = try std.fs.path.join(a, &.{ env.path, "usr", "share", "dinit.d", "ntpd" });

    // The order of the packages does not matter.
    try reconcileDinit(&env.ctx, &.{ ntpd, network }, &.{});
    try std.testing.expectEqualStrings(
        "type = process\ncommand = /bin/ntpd\nwaits-for = network\n",
        try std.Io.Dir.cwd().readFileAlloc(path.currentIo(), file, a, .limited(4096)),
    );

    // Removing the other package must not leave a service dinit cannot load.
    try reconcileDinit(&env.ctx, &.{ntpd}, &.{ ntpd, network });
    try std.testing.expectEqualStrings(
        "type = process\ncommand = /bin/ntpd\nafter = network\n",
        try std.Io.Dir.cwd().readFileAlloc(path.currentIo(), file, a, .limited(4096)),
    );
}

test "a service waits for an instance of an installed template" {
    const th = @import("test_helpers.zig");
    var env = try th.createTestEnv();
    defer {
        env.cleanup();
        std.testing.allocator.destroy(env);
    }
    const allocator = env.ctx.allocator;
    var installed = std.StringHashMap(void).init(allocator);
    defer installed.deinit();
    try installed.put("network@", {});

    var service = meta.Service.init(allocator);
    defer service.deinit(allocator);
    service.name = try allocator.dupe(u8, "worker");
    service.log = .none;
    try service.command.append(allocator, try allocator.dupe(u8, "/bin/worker"));
    try service.waits_for.append(allocator, try allocator.dupe(u8, "network@eth0"));
    try service.waits_for.append(allocator, try allocator.dupe(u8, "clock@utc"));
    try writeDinitService(&env.ctx, env.path, &service, &installed);

    const file = try std.fs.path.join(allocator, &.{ env.path, "worker" });
    defer allocator.free(file);
    const content = try std.Io.Dir.cwd().readFileAlloc(path.currentIo(), file, allocator, .limited(4096));
    defer allocator.free(content);
    try std.testing.expectEqualStrings("type = process\ncommand = /bin/worker\nwaits-for = network@eth0\nafter = clock@utc\n", content);
}

test "a daemon's readiness becomes a dinit setting" {
    const th = @import("test_helpers.zig");
    var env = try th.createTestEnv();
    defer {
        env.cleanup();
        std.testing.allocator.destroy(env);
    }
    const allocator = env.ctx.allocator;
    var installed = std.StringHashMap(void).init(allocator);
    defer installed.deinit();

    for ([_]struct { readiness: meta.Readiness, setting: []const u8 }{
        .{ .readiness = .{ .fd = 3 }, .setting = "pipefd:3" },
        .{ .readiness = .{ .variable = "READY_FD" }, .setting = "pipevar:READY_FD" },
    }) |case| {
        var service = meta.Service.init(allocator);
        defer service.deinit(allocator);
        service.name = try allocator.dupe(u8, "worker");
        service.log = .none;
        service.ready_notification = try case.readiness.dupe(allocator);
        try service.command.append(allocator, try allocator.dupe(u8, "/bin/worker"));
        try writeDinitService(&env.ctx, env.path, &service, &installed);

        const file = try std.fs.path.join(allocator, &.{ env.path, "worker" });
        defer allocator.free(file);
        const content = try std.Io.Dir.cwd().readFileAlloc(path.currentIo(), file, allocator, .limited(4096));
        defer allocator.free(content);
        const expected = try allocator.print("type = process\ncommand = /bin/worker\nready-notification = {s}\n", .{case.setting});
        defer allocator.free(expected);
        try std.testing.expectEqualStrings(expected, content);
    }
}

fn writeEssentialFixture(ctx: *mere.Context, arena: std.mem.Allocator, root: []const u8, name: []const u8, essential: bool) !generation.PackageEntry {
    const dir = try std.fs.path.join(arena, &.{ root, name });
    try path.ensureDirExists(dir);
    var data = meta.Data.init(ctx.allocator);
    defer data.deinit();
    var service = meta.Service.init(ctx.allocator);
    service.name = try ctx.allocator.dupe(u8, name);
    service.service_type = .daemon;
    service.essential = essential;
    try service.command.append(ctx.allocator, try ctx.allocator.dupe(u8, "/bin/true"));
    try data.services.append(ctx.allocator, service);
    try meta.writeFile(ctx, dir, &data);
    return .{ .name = name, .version = "1", .release = 1, .arch = "any", .store_path = dir, .content_hash = repeat("0", 64) };
}

test "reconcileDinit exposes the essential bundle through mere-essential.d" {
    const th = @import("test_helpers.zig");
    var env = try th.createTestEnv();
    defer {
        env.cleanup();
        std.testing.allocator.destroy(env);
    }
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const entry = try writeEssentialFixture(&env.ctx, a, env.path, "must-run", true);

    try reconcileDinit(&env.ctx, &.{entry}, &.{});

    const link = try std.fs.path.join(a, &.{ env.path, "usr", "share", "dinit.d", "mere-essential.d", "mere-essential" });
    var target_buf: [std.fs.max_path_bytes]u8 = undefined;
    const target_len = try std.Io.Dir.readLinkAbsolute(path.currentIo(), link, &target_buf);
    try std.testing.expectEqualStrings("../mere-essential", target_buf[0..target_len]);
    // The link must resolve to the generated bundle, since dinit follows it.
    const bundle = try std.Io.Dir.cwd().readFileAlloc(path.currentIo(), link, a, .limited(4096));
    try std.testing.expect(std.mem.indexOf(u8, bundle, "depends-on = must-run\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, bundle, "# mere: essential = true\n") != null);
}

test "reconcileDinit rejects package services named like the essential bundle" {
    const th = @import("test_helpers.zig");
    var env = try th.createTestEnv();
    defer {
        env.cleanup();
        std.testing.allocator.destroy(env);
    }
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "mere-essential", "mere-essential.d" }) |reserved| {
        const entry = try writeEssentialFixture(&env.ctx, a, env.path, reserved, false);
        try std.testing.expectError(error.DuplicateService, reconcileDinit(&env.ctx, &.{entry}, &.{}));
    }
}

test "dinit commands keep each argument as one word" {
    const th = @import("test_helpers.zig");
    var env = try th.createTestEnv();
    defer {
        env.cleanup();
        std.testing.allocator.destroy(env);
    }
    const allocator = env.ctx.allocator;
    var content: std.ArrayList(u8) = .empty;
    defer content.deinit(allocator);

    // Plain words are written exactly as before.
    try appendCommand(&env.ctx, &content, "svc", "command = ", &.{ "/usr/bin/dropbear", "-p", "0.0.0.0:22", "[::]:22", "--address=unix:path=/run/x" });
    try std.testing.expectEqualStrings("command = /usr/bin/dropbear -p 0.0.0.0:22 [::]:22 --address=unix:path=/run/x\n", content.items);

    // Whitespace, quoting characters, comments, variables and empty words are protected.
    content.clearRetainingCapacity();
    try appendCommand(&env.ctx, &content, "svc", "command = ", &.{
        "/bin/sh", "-c", "install -d /run/x && exec x", "say \"hi\"", "back\\slash", "a #b", "$HOME", "",
    });
    try std.testing.expectEqualStrings(
        "command = /bin/sh -c \"install -d /run/x && exec x\" \"say \\\"hi\\\"\" \"back\\\\slash\" \"a #b\" \"$$HOME\" \"\"\n",
        content.items,
    );

    // No arguments writes nothing, so an absent stop-command stays absent.
    content.clearRetainingCapacity();
    try appendCommand(&env.ctx, &content, "svc", "stop-command = ", &.{});
    try std.testing.expectEqual(@as(usize, 0), content.items.len);
}

test "dinit commands refuse an argument that would start a new setting" {
    const th = @import("test_helpers.zig");
    var env = try th.createTestEnv();
    defer {
        env.cleanup();
        std.testing.allocator.destroy(env);
    }
    var content: std.ArrayList(u8) = .empty;
    defer content.deinit(env.ctx.allocator);
    for ([_][]const u8{ "a\nb", "a\rb", "a\x00b" }) |bad| {
        try std.testing.expectError(
            error.InvalidInput,
            appendCommand(&env.ctx, &content, "svc", "command = ", &.{ "/bin/true", bad }),
        );
        const diagnostic = env.ctx.getDiagnosticContext();
        try std.testing.expectEqualStrings("svc", diagnostic.subject.?);
        try std.testing.expect(std.mem.indexOf(u8, diagnostic.details orelse "", "argument 2") != null);
    }
}

test "reconcileDinit writes service arguments that contain spaces as one word" {
    const th = @import("test_helpers.zig");
    var env = try th.createTestEnv();
    defer {
        env.cleanup();
        std.testing.allocator.destroy(env);
    }
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const entry = try writeEssentialFixture(&env.ctx, a, env.path, "quoted", false);
    // The fixture's command is replaced on disk with one that needs quoting.
    var data = meta.Data.init(env.ctx.allocator);
    defer data.deinit();
    var service = meta.Service.init(env.ctx.allocator);
    service.name = try env.ctx.allocator.dupe(u8, "quoted");
    service.service_type = .daemon;
    try service.command.append(env.ctx.allocator, try env.ctx.allocator.dupe(u8, "/bin/sh"));
    try service.command.append(env.ctx.allocator, try env.ctx.allocator.dupe(u8, "-c"));
    try service.command.append(env.ctx.allocator, try env.ctx.allocator.dupe(u8, "echo one && echo two"));
    try data.services.append(env.ctx.allocator, service);
    try meta.writeFile(&env.ctx, entry.store_path, &data);

    try reconcileDinit(&env.ctx, &.{entry}, &.{});

    const service_path = try std.fs.path.join(a, &.{ env.path, "usr", "share", "dinit.d", "quoted" });
    const written = try std.Io.Dir.cwd().readFileAlloc(path.currentIo(), service_path, a, .limited(4096));
    try std.testing.expect(std.mem.indexOf(u8, written, "command = /bin/sh -c \"echo one && echo two\"\n") != null);
}

/// Split a dinit setting value into words using the rules in dinit-service(5):
/// whitespace separates words, double quotes group, a backslash escapes the next
/// byte (even inside quotes), `$$` is a literal dollar sign, and `#` after
/// whitespace starts a comment. Used to check that the generated text means what
/// the recipe said.
fn dinitWords(allocator: std.mem.Allocator, value: []const u8) ![][]u8 {
    var words: std.ArrayList([]u8) = .empty;
    errdefer {
        for (words.items) |word| allocator.free(word);
        words.deinit(allocator);
    }
    var current: std.ArrayList(u8) = .empty;
    defer current.deinit(allocator);
    var in_word = false;
    var quoted = false;
    var i: usize = 0;
    while (i < value.len) : (i += 1) {
        const byte = value[i];
        if (byte == '\\' and i + 1 < value.len) {
            i += 1;
            try current.append(allocator, value[i]);
            in_word = true;
        } else if (byte == '"') {
            quoted = !quoted;
            in_word = true;
        } else if (byte == '$' and i + 1 < value.len and value[i + 1] == '$') {
            i += 1;
            try current.append(allocator, '$');
            in_word = true;
        } else if (!quoted and byte == '#' and !in_word) {
            break;
        } else if (!quoted and (byte == ' ' or byte == '\t')) {
            if (in_word) try words.append(allocator, try current.toOwnedSlice(allocator));
            in_word = false;
        } else {
            try current.append(allocator, byte);
            in_word = true;
        }
    }
    if (in_word) try words.append(allocator, try current.toOwnedSlice(allocator));
    return words.toOwnedSlice(allocator);
}

test "dinit reads quoted service commands back as the original arguments" {
    const th = @import("test_helpers.zig");
    var env = try th.createTestEnv();
    defer {
        env.cleanup();
        std.testing.allocator.destroy(env);
    }
    const allocator = env.ctx.allocator;
    const original = [_][]const u8{
        "/bin/sh",   "-c",        "install -d /run/x && exec x", "say \"hi\"", "back\\slash",
        "a #b",      "#leading",  "$HOME",                       "${X}",       "",
        "[::]:22",   "'literal'", "*.conf",                      "a;b|c&d",    "caf\xc3\xa9",
        "tab\there",
    };
    for ([_][]const u8{ "command = ", "stop-command = " }) |prefix| {
        var content: std.ArrayList(u8) = .empty;
        defer content.deinit(allocator);
        try appendCommand(&env.ctx, &content, "svc", prefix, &original);
        try std.testing.expect(std.mem.startsWith(u8, content.items, prefix));
        try std.testing.expectEqual(@as(u8, '\n'), content.items[content.items.len - 1]);
        const line = content.items[prefix.len .. content.items.len - 1];
        const words = try dinitWords(allocator, line);
        defer {
            for (words) |word| allocator.free(word);
            allocator.free(words);
        }
        try std.testing.expectEqual(original.len, words.len);
        for (original, words) |want, got| try std.testing.expectEqualStrings(want, got);
    }
}

fn sweepStage(allocator: std.mem.Allocator, a_dir: []const u8, b_dir: []const u8, root: []const u8) !void {
    var base = mere.Context.init(std.testing.allocator, root);
    defer base.deinit();
    var ctx = base;
    ctx.allocator = allocator;
    const a: generation.PackageEntry = .{ .name = "a", .version = "1", .release = 1, .arch = "any", .store_path = a_dir, .content_hash = repeat("0", 64) };
    const b: generation.PackageEntry = .{ .name = "b", .version = "1", .release = 1, .arch = "any", .store_path = b_dir, .content_hash = repeat("0", 64) };
    reconcileDinit(&ctx, &.{ a, b }, &.{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return err,
    };
}

test "reconcileDinit releases its allocations on every failure point" {
    const th = @import("test_helpers.zig");
    var env = try th.createTestEnv();
    defer {
        env.cleanup();
        std.testing.allocator.destroy(env);
    }
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const aa = arena.allocator();
    const a = try writeEssentialFixture(&env.ctx, aa, env.path, "svc-a", true);
    const b = try writeEssentialFixture(&env.ctx, aa, env.path, "svc-b", false);
    // Each run replaces the tree from the previous one, so the sweep is repeatable.
    try std.testing.checkAllAllocationFailures(std.testing.allocator, sweepStage, .{ a.store_path, b.store_path, env.path });
}

test "a service tree that cannot be prepared or published says why" {
    const th = @import("test_helpers.zig");
    var env = try th.createTestEnv();
    defer {
        env.cleanup();
        std.testing.allocator.destroy(env);
    }
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const ctx = &env.ctx;
    const io = path.currentIo();

    const bad = try writeEssentialFixture(ctx, arena.allocator(), env.path, "bad", false);
    const again = try writeEssentialFixture(ctx, arena.allocator(), env.path, "again", false);
    try std.testing.expectError(error.DuplicateService, reconcileDinit(ctx, &.{ again, again }, &.{}));
    try mere.errors.expectExplained(ctx, error.DuplicateService, .{ .subject = "/again", .details = "service again" });

    try env.tmp.dir.writeFile(io, .{ .sub_path = "bad/.mere/meta.kdl", .data = "services { service \"a/b\" { type \"daemon\"; }; }" });
    try std.testing.expectError(error.InvalidInput, reconcileDinit(ctx, &.{bad}, &.{}));
    try mere.errors.expectExplained(ctx, error.InvalidInput, .{ .subject = "/bad", .details = "a/b" });

    try env.tmp.dir.writeFile(io, .{ .sub_path = "bad/.mere/meta.kdl", .data = "services {" });
    try std.testing.expectError(error.InvalidInput, reconcileDinit(ctx, &.{bad}, &.{}));
    try mere.errors.expectExplained(ctx, error.InvalidInput, .{ .subject = "bad/.mere/meta.kdl", .details = "not valid KDL" });

    // A backup that an earlier failure left behind is never overwritten.
    try env.tmp.dir.createDirPath(io, "usr/share/dinit.d.mere-old");
    try std.testing.expectError(error.FileSystem, reconcileDinit(ctx, &.{again}, &.{}));
    try mere.errors.expectExplained(ctx, error.FileSystem, .{ .subject = "dinit.d.mere-old", .details = "left" });
    try env.tmp.dir.deleteDir(io, "usr/share/dinit.d.mere-old");

    try env.tmp.dir.deleteTree(io, "usr");
    try env.tmp.dir.writeFile(io, .{ .sub_path = "usr", .data = "" });
    try std.testing.expectError(error.FileSystem, reconcileDinit(ctx, &.{again}, &.{}));
    try mere.errors.expectExplained(ctx, error.FileSystem, .{ .subject = "dinit.d.mere-new", .details = "(NotDir)" });
}

test "a service tree that is neither published nor put back says both" {
    const th = @import("test_helpers.zig");
    var env = try th.createTestEnv();
    defer {
        env.cleanup();
        std.testing.allocator.destroy(env);
    }
    const ctx = &env.ctx;
    const io = path.currentIo();
    try env.tmp.dir.createDirPath(io, "dinit.d");
    const service_root = try std.fs.path.join(ctx.allocator, &.{ env.path, "dinit.d" });
    // There is no new tree to publish.
    var staged: StagedDinit = .{
        .allocator = ctx.allocator,
        .service_root = service_root,
        .stage_root = try ctx.allocator.print("{s}.mere-new", .{service_root}),
    };
    defer staged.discard(ctx);

    fault_injection.setForTest(.service_tree_before_restore, .fail);
    defer fault_injection.clearForTest();
    try std.testing.expectError(error.FileSystem, staged.commit(ctx));
    try mere.errors.expectExplained(ctx, error.FileSystem, .{ .subject = "/dinit.d", .details = "(FileNotFound)" });
    try mere.errors.expectExplained(ctx, error.FileSystem, .{ .details = "dinit.d.mere-old" });
    try mere.errors.expectExplained(ctx, error.FileSystem, .{ .details = "(InjectedFailure)" });

    // The copy is kept, so a rollback can still put it back.
    try staged.rollback(ctx);
    try env.tmp.dir.access(io, "dinit.d", .{});
}
