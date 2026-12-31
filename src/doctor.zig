//! `mere doctor`: one look at whether a root is ready to use, from what
//! is already on disk. It reads and verifies; it changes nothing and needs
//! no network.

const std = @import("std");
const mere = @import("mere.zig");
const Context = mere.Context;
const errors = @import("errors.zig");
const config = @import("config.zig");
const etc = @import("etc.zig");
const namespace = @import("namespace.zig");
const path_mod = @import("path.zig");
const repo_sources = @import("repo_sources.zig");
const RepoCache = @import("repocache.zig").RepoCache;
const sign = @import("sign.zig");
const verify = @import("verify.zig");

pub const Kind = enum {
    /// The root has a store, which alone marks it initialized:
    /// `store init --no-defaults` writes no configuration.
    root,
    /// The configuration parses.
    config,
    /// One repository: a trusted key is installed for it, and its metadata
    /// verifies.
    repository,
    /// `mere store verify`, without recomputing content hashes.
    store,
    /// /etc against the defaults of the active system generation.
    etc,
    /// What `mere shell` and builds need from the kernel.
    namespaces,
};

pub const Status = enum {
    ok,
    /// Worth knowing; nothing is wrong.
    info,
    /// Something some commands need is missing.
    warning,
    /// Something is wrong with the root.
    problem,
};

pub const Check = struct {
    kind: Kind,
    /// What the check is about, such as a repository's name.
    subject: ?[]const u8 = null,
    status: Status,
    summary: []const u8,
    /// The command to run next.
    fix: ?[]const u8 = null,
};

pub const Report = struct {
    /// Everything the report holds, itself included.
    arena: std.heap.ArenaAllocator,
    checks: []const Check,

    pub fn count(self: *const Report, status: Status) usize {
        var n: usize = 0;
        for (self.checks) |check| {
            if (check.status == status) n += 1;
        }
        return n;
    }

    pub fn destroy(self: *Report) void {
        var arena = self.arena;
        arena.deinit();
    }
};

pub const Options = struct {
    /// Run `store verify`'s checks, the slowest part.
    store: bool = true,
    /// The time to measure repository ages from, for tests.
    now: ?u64 = null,
};

/// Look at the root. A check that cannot be made is reported as a problem
/// in the report; only running out of memory fails the call.
pub fn run(ctx: *Context, options: Options) error{OutOfMemory}!*Report {
    var arena: std.heap.ArenaAllocator = .init(ctx.allocator);
    errdefer arena.deinit();
    const a = arena.allocator();
    var root_buf: [std.fs.max_path_bytes + 16]u8 = undefined;
    var doctor: Doctor = .{
        .ctx = ctx,
        .a = a,
        .root_flag = errors.rootFlag(&root_buf, ctx.root_path),
        .now = options.now orelse @intCast(std.Io.Clock.real.now(path_mod.currentIo()).toSeconds()),
    };

    // Without a store there is nothing else to look at, and without a
    // configuration no repository or trusted key to check the store with.
    if (try doctor.checkRoot()) {
        if (try doctor.checkConfig()) |cfg| {
            try doctor.checkRepositories(cfg);
            if (options.store) try doctor.checkStore();
        }
        try doctor.checkEtc();
    }
    try doctor.checkNamespaces(namespace.probeCapabilities(ctx));

    const report = try a.create(Report);
    report.* = .{ .arena = undefined, .checks = doctor.checks.items };
    report.arena = arena;
    return report;
}

const Doctor = struct {
    ctx: *Context,
    a: std.mem.Allocator,
    root_flag: []const u8,
    now: u64,
    checks: std.ArrayList(Check) = .empty,
    /// The root has no config.kdl.
    config_missing: bool = false,

    fn add(self: *Doctor, check: Check) error{OutOfMemory}!void {
        try self.checks.append(self.a, check);
    }

    fn fix(self: *Doctor, comptime command: []const u8) error{OutOfMemory}![]const u8 {
        return self.a.print("mere {s}" ++ command, .{self.root_flag});
    }

    /// Forget what earlier calls recorded, so that `reason` describes only
    /// the call that comes next. Every check calls it before each call whose
    /// failure it reports.
    fn fresh(self: *Doctor) void {
        self.ctx.resetDiagnostics();
    }

    /// The error's own text, with what the failed call recorded about it:
    /// "permission denied: failed to read /etc template (<path>)".
    fn reason(self: *Doctor, err: anyerror) error{OutOfMemory}![]const u8 {
        const record = self.ctx.getDiagnosticContext();
        const bound = record.err == null or record.explains(err);
        const general = errors.getUserFriendlyMessage(err);
        const details: ?[]const u8 = if (bound) record.details else null;
        const subject: ?[]const u8 = if (bound) record.subject else null;
        const text = if (details) |d|
            (if (subject) |s| try self.a.print("{s}: {s} ({s})", .{ general, d, s }) else try self.a.print("{s}: {s}", .{ general, d }))
        else if (subject) |s|
            try self.a.print("{s} ({s})", .{ general, s })
        else
            general;
        self.ctx.resetDiagnostics();
        return text;
    }

    /// The store marks an initialized root; `store init --no-defaults`
    /// writes no configuration, and none is a valid, empty one.
    fn checkRoot(self: *Doctor) error{OutOfMemory}!bool {
        const store_path = try std.fs.path.join(self.a, &.{ self.ctx.root_path, "mere", "store" });
        std.Io.Dir.accessAbsolute(path_mod.currentIo(), store_path, .{}) catch |err| {
            const summary = if (err == error.FileNotFound)
                try self.a.print("{s} is not initialized: {s} does not exist", .{ self.ctx.root_path, store_path })
            else
                try self.a.print("{s} cannot be read: {s}", .{ store_path, errors.getUserFriendlyMessage(err) });
            try self.add(.{
                .kind = .root,
                .status = .problem,
                .summary = summary,
                .fix = if (err == error.FileNotFound) try self.fix("store init") else null,
            });
            return false;
        };
        try self.add(.{ .kind = .root, .status = .ok, .summary = try self.a.print("{s} is initialized", .{self.ctx.root_path}) });
        return true;
    }

    fn checkConfig(self: *Doctor) error{OutOfMemory}!?*config.Config {
        const config_path = try std.fs.path.join(self.a, &.{ self.ctx.root_path, "mere", "config.kdl" });
        self.config_missing = if (std.Io.Dir.accessAbsolute(path_mod.currentIo(), config_path, .{})) false else |err| err == error.FileNotFound;
        self.fresh();
        const cfg = self.ctx.getConfig() catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            try self.add(.{ .kind = .config, .status = .problem, .summary = try self.a.print("{s} cannot be loaded: {s}", .{ config_path, try self.reason(err) }) });
            return null;
        };
        if (self.config_missing) {
            try self.add(.{ .kind = .config, .status = .info, .summary = try self.a.print("{s} does not exist, so the defaults apply", .{config_path}) });
        } else {
            try self.add(.{ .kind = .config, .status = .ok, .summary = try self.a.print("{s} loads", .{config_path}) });
        }
        return cfg;
    }

    fn checkRepositories(self: *Doctor, cfg: *const config.Config) error{OutOfMemory}!void {
        self.fresh();
        var keys = sign.loadAllKeys(self.ctx) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            try self.add(.{ .kind = .repository, .status = .problem, .summary = try self.a.print("the trusted keys cannot be loaded: {s}", .{try self.reason(err)}) });
            return;
        };
        defer {
            for (keys.items) |*key| key.deinit(self.ctx.allocator);
            keys.deinit(self.ctx.allocator);
        }

        self.fresh();
        var caches = repo_sources.createCaches(self.ctx, cfg) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            try self.add(.{ .kind = .repository, .status = .problem, .summary = try self.a.print("the repositories cannot be set up: {s}", .{try self.reason(err)}) });
            return;
        };
        defer {
            for (caches.items) |cache| {
                cache.deinit();
                self.ctx.allocator.destroy(cache);
            }
            caches.deinit(self.ctx.allocator);
        }

        // A root may be meant to have none, such as one only built into,
        // so this is not a problem of its own. Without a configuration,
        // `store init` adds the official repository; with one, it keeps it.
        if (caches.items.len == 0) {
            try self.add(.{
                .kind = .repository,
                .status = .warning,
                .summary = "no repository is configured or discovered, so packages can only come from local builds",
                .fix = if (self.config_missing) try self.fix("store init") else null,
            });
            return;
        }

        for (caches.items) |cache| {
            const name = try self.a.dupe(u8, cache.name);
            if (cache.trusted_fingerprints.len == 0) {
                try self.add(.{
                    .kind = .repository,
                    .subject = name,
                    .status = .problem,
                    .summary = "its configuration names no trusted-fingerprints, so its metadata cannot be verified",
                });
                continue;
            }
            if (!hasTrustedKey(cache.trusted_fingerprints, keys.items)) {
                const keys_dir = try std.fs.path.join(self.a, &.{ self.ctx.root_path, "mere", "keys" });
                try self.add(.{
                    .kind = .repository,
                    .subject = name,
                    .status = .problem,
                    .summary = try self.a.print("no key it trusts is installed in {s} or ~/.mere/keys, so its metadata cannot be verified", .{keys_dir}),
                });
                continue;
            }

            self.fresh();
            cache.ensureRepository(keys.items) catch |err| {
                if (err == error.OutOfMemory) return error.OutOfMemory;
                const why = try self.reason(err);
                // A copy with no sync record was never fetched, which says
                // more than the file that is missing.
                const never = !cache.is_local and if (cache.syncedAt()) |at| at == null else |sync_err| switch (sync_err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    // A record that cannot be read says nothing about
                    // whether the copy was fetched.
                    else => blk: {
                        self.ctx.debug("repository {s}: sync record not read: {s}", .{ cache.name, @errorName(sync_err) });
                        break :blk false;
                    },
                };
                self.ctx.resetDiagnostics();
                try self.add(.{
                    .kind = .repository,
                    .subject = name,
                    .status = .problem,
                    // The record's absence is a hint, not proof: one that
                    // is damaged reads as absent too, so the reason stays.
                    .summary = try self.a.print("it has {s}no metadata that verifies: {s}", .{ if (never) "no record of a sync and " else "", why }),
                    .fix = try self.fix("sync"),
                });
                continue;
            };
            const synced = try self.syncRecord(cache);
            const summary = if (cache.is_local)
                "its local metadata verifies"
            else if (synced) |at|
                try self.a.print("its metadata verifies; synced {s}", .{try age(self.a, self.now, at)})
            else
                "its metadata verifies";
            try self.add(.{ .kind = .repository, .subject = name, .status = .ok, .summary = summary });
        }
    }

    /// When the repository's copy was synced. A record that cannot be read
    /// only leaves the age out, so it is no failure of its own.
    fn syncRecord(self: *Doctor, cache: *RepoCache) error{OutOfMemory}!?u64 {
        return cache.syncedAt() catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => {
                self.ctx.debug("repository {s}: sync record not read: {s}", .{ cache.name, @errorName(err) });
                self.ctx.resetDiagnostics();
                return null;
            },
        };
    }

    fn checkStore(self: *Doctor) error{OutOfMemory}!void {
        self.fresh();
        var result = verify.verifyAll(self.ctx, .{
            .verify_store = true,
            .verify_profiles = true,
            .verify_gc_roots = true,
            .full_hash = false,
        }) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            try self.add(.{
                .kind = .store,
                .status = .problem,
                .summary = try self.a.print("the store cannot be verified: {s}", .{try self.reason(err)}),
                .fix = try self.fix("store verify"),
            });
            return;
        };
        defer result.deinit(self.ctx.allocator);

        const issues = result.issues.items.len;
        if (issues == 0) {
            try self.add(.{ .kind = .store, .status = .ok, .summary = try self.a.print(
                "{d} store objects, {d} profile realizations and {d} GC roots verify",
                .{ result.store_checked, result.profile_realizations_checked, result.gc_roots_checked },
            ) });
            return;
        }
        try self.add(.{
            .kind = .store,
            .status = .problem,
            .summary = try issueSummary(self.a, result.issues.items),
            .fix = try self.fix("store verify"),
        });
    }

    fn checkEtc(self: *Doctor) error{OutOfMemory}!void {
        self.fresh();
        var status = etc.collectActiveStatus(self.ctx) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            if (err == error.NoActiveGeneration) {
                self.ctx.resetDiagnostics();
                try self.add(.{ .kind = .etc, .status = .info, .summary = "the system profile has no active generation, so /etc has no defaults to compare" });
                return;
            }
            try self.add(.{ .kind = .etc, .status = .warning, .summary = try self.a.print("/etc cannot be compared with its defaults: {s}", .{try self.reason(err)}) });
            return;
        };
        defer status.deinit();

        if (status.differing == 0 and status.missing == 0) {
            try self.add(.{ .kind = .etc, .status = .ok, .summary = try self.a.print("all {d} files match their defaults", .{status.identical}) });
            return;
        }
        try self.add(.{
            .kind = .etc,
            .status = .info,
            .summary = try etcSummary(self.a, status.differing, status.missing, status.differing + status.missing + status.identical),
            .fix = try self.fix("etc status"),
        });
    }

    fn checkNamespaces(self: *Doctor, found: namespace.Capabilities) error{OutOfMemory}!void {
        if (found.user_namespaces == false) {
            try self.add(.{
                .kind = .namespaces,
                .status = .warning,
                .summary = if (found.overlayfs == false)
                    "user namespaces are disabled (user.max_user_namespaces is 0), so mere shell and builds cannot run; raise it with sysctl; overlayfs is not available either, so mere shell will also need --no-etc-overlay"
                else
                    "user namespaces are disabled (user.max_user_namespaces is 0), so mere shell and builds cannot run; raise it with sysctl",
            });
        } else if (found.overlayfs == false) {
            try self.add(.{
                .kind = .namespaces,
                .status = .warning,
                .summary = "overlayfs is not available, so mere shell needs --no-etc-overlay",
            });
        } else if (found.user_namespaces == null or found.overlayfs == null) {
            // Unread is not missing: the setup itself says what fails.
            try self.add(.{
                .kind = .namespaces,
                .status = .info,
                .summary = if (found.user_namespaces == null and found.overlayfs == null)
                    "neither user namespace nor overlayfs support could be read from /proc"
                else if (found.user_namespaces == null)
                    "overlayfs is available; user namespace support could not be read from /proc"
                else
                    "user namespaces are available; overlayfs support could not be read from /proc",
            });
        } else {
            try self.add(.{ .kind = .namespaces, .status = .ok, .summary = "user namespaces and overlayfs are available" });
        }
    }
};

/// "2 files differ from their defaults and 1 is missing, of 40", leaving
/// out a count that is zero.
fn etcSummary(a: std.mem.Allocator, differing: usize, missing: usize, total: usize) error{OutOfMemory}![]const u8 {
    const differ_text = try a.print("{d} {s}", .{ differing, if (differing == 1) "file differs from its default" else "files differ from their defaults" });
    if (missing == 0) return a.print("{s}, of {d}", .{ differ_text, total });
    const missing_text = try a.print("{d} {s} missing", .{ missing, if (missing == 1) "is" else "are" });
    if (differing == 0) return a.print("{d} {s}, of {d}", .{ missing, if (missing == 1) "file is missing" else "files are missing", total });
    return a.print("{s} and {s}, of {d}", .{ differ_text, missing_text, total });
}

/// "3 issues found: 2 in the store, 1 in profiles", counted from the issues
/// themselves so the parts always add up to the total.
fn issueSummary(a: std.mem.Allocator, issues: []const verify.Issue) error{OutOfMemory}![]const u8 {
    var counts = std.EnumArray(verify.IssueKind, usize).initFill(0);
    for (issues) |issue| counts.getPtr(issue.kind).* += 1;
    var text: std.Io.Writer.Allocating = .init(a);
    const w = &text.writer;
    w.print("{d} {s} found", .{ issues.len, if (issues.len == 1) "issue" else "issues" }) catch return error.OutOfMemory;
    var separator: []const u8 = ": ";
    for ([_]struct { verify.IssueKind, []const u8 }{
        .{ .store, "in the store" },
        .{ .profile, "in profiles" },
        .{ .gc_roots, "in GC roots" },
        .{ .trust, "about trust" },
    }) |part| {
        const n = counts.get(part[0]);
        if (n == 0) continue;
        w.print("{s}{d} {s}", .{ separator, n, part[1] }) catch return error.OutOfMemory;
        separator = ", ";
    }
    return text.written();
}

/// Whether a key with one of `fingerprints` is installed.
fn hasTrustedKey(fingerprints: []const []const u8, keys: []const sign.LoadedKey) bool {
    for (fingerprints) |fingerprint| {
        for (keys) |key| {
            if (std.mem.eql(u8, key.fingerprint, fingerprint)) return true;
        }
    }
    return false;
}

/// How long before `now` the time `at` was, roughly: "just now",
/// "5 minutes ago", "3 hours ago", "2 days ago"; "in the future" for a
/// clock that has gone back.
pub fn age(a: std.mem.Allocator, now: u64, at: u64) error{OutOfMemory}![]const u8 {
    if (at > now) return "in the future";
    const seconds = now - at;
    const units = [_]struct { size: u64, name: []const u8 }{
        .{ .size = 86400, .name = "day" },
        .{ .size = 3600, .name = "hour" },
        .{ .size = 60, .name = "minute" },
    };
    for (units) |unit| {
        const n = seconds / unit.size;
        if (n > 0) return a.print("{d} {s}{s} ago", .{ n, unit.name, if (n == 1) "" else "s" });
    }
    return "just now";
}

test "age rounds down to the largest whole unit" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("just now", try age(a, 100, 70));
    try std.testing.expectEqualStrings("1 minute ago", try age(a, 100, 40));
    try std.testing.expectEqualStrings("2 hours ago", try age(a, 3 * 3600, 3600 - 1));
    try std.testing.expectEqualStrings("3 days ago", try age(a, 3 * 86400 + 5, 0));
    try std.testing.expectEqualStrings("in the future", try age(a, 0, 1));
}

test "an uninitialized root is the only problem reported, with store init as the fix" {
    const helpers = @import("test_helpers.zig");
    var env = try helpers.createTestEnv();
    defer {
        env.cleanup();
        std.testing.allocator.destroy(env);
    }
    const report = try run(&env.ctx, .{});
    defer report.destroy();

    try std.testing.expectEqual(Kind.root, report.checks[0].kind);
    try std.testing.expectEqual(Status.problem, report.checks[0].status);
    const fix = try std.fmt.allocPrint(std.testing.allocator, "mere --root {s} store init", .{env.path});
    defer std.testing.allocator.free(fix);
    try std.testing.expectEqualStrings(fix, report.checks[0].fix.?);
    // Only the machine's own checks follow.
    try std.testing.expectEqual(@as(usize, 2), report.checks.len);
    try std.testing.expectEqual(Kind.namespaces, report.checks[1].kind);
    try std.testing.expectEqual(@as(usize, 1), report.count(.problem));
}

test "a repository without an installed trusted key is a problem; the rest is checked" {
    const helpers = @import("test_helpers.zig");
    var env = try helpers.createTestEnv();
    defer {
        env.cleanup();
        std.testing.allocator.destroy(env);
    }
    const io = path_mod.currentIo();
    try env.tmp.dir.createDirPath(io, "mere/store");
    // As `mere store init` leaves it.
    try env.tmp.dir.createDirPath(io, "mere/profiles/system");
    try env.tmp.dir.createDirPath(io, "mere/gc-roots/profiles");
    try env.tmp.dir.writeFile(io, .{ .sub_path = "mere/config.kdl", .data =
        \\repo "main" {
        \\    url "https://repo.invalid/main"
        \\    trusted-fingerprints "0000000000000000000000000000000000000000000000000000000000000000"
        \\}
        \\
    });

    const report = try run(&env.ctx, .{ .now = 1000 });
    defer report.destroy();

    const kinds = [_]Kind{ .root, .config, .repository, .store, .etc, .namespaces };
    try std.testing.expectEqual(kinds.len, report.checks.len);
    for (kinds, report.checks) |kind, check| try std.testing.expectEqual(kind, check.kind);
    try std.testing.expectEqual(Status.ok, report.checks[0].status);
    try std.testing.expectEqual(Status.ok, report.checks[1].status);
    const repository = report.checks[2];
    try std.testing.expectEqualStrings("main", repository.subject.?);
    try std.testing.expectEqual(Status.problem, repository.status);
    try std.testing.expect(std.mem.indexOf(u8, repository.summary, "no key it trusts") != null);
    try std.testing.expectEqual(Status.ok, report.checks[3].status);
    try std.testing.expectEqual(Status.info, report.checks[4].status);
    try std.testing.expectEqual(@as(usize, 1), report.count(.problem));
}

test "a repository whose key is installed but has never been synced needs a sync" {
    const helpers = @import("test_helpers.zig");
    var env = try helpers.createTestEnv();
    defer {
        env.cleanup();
        std.testing.allocator.destroy(env);
    }
    const io = path_mod.currentIo();
    try env.tmp.dir.createDirPath(io, "mere/store");
    // As `mere store init` leaves it.
    try env.tmp.dir.createDirPath(io, "mere/profiles/system");
    try env.tmp.dir.createDirPath(io, "mere/gc-roots/profiles");
    try env.tmp.dir.createDirPath(io, "mere/keys");
    var pair = try sign.generateKeyPair();
    defer pair.secret_key.deinit();
    const public = pair.public_key;
    const key_path = try std.fs.path.join(std.testing.allocator, &.{ env.path, "mere", "keys", "main.pub" });
    defer std.testing.allocator.free(key_path);
    try public.saveToFile(&env.ctx, key_path);
    const fingerprint = try public.fingerprint(std.testing.allocator);
    defer std.testing.allocator.free(fingerprint);
    const cfg = try std.fmt.allocPrint(std.testing.allocator,
        \\repo "main" {{
        \\    url "https://repo.invalid/main"
        \\    trusted-fingerprints "{s}"
        \\}}
        \\
    , .{fingerprint});
    defer std.testing.allocator.free(cfg);
    try env.tmp.dir.writeFile(io, .{ .sub_path = "mere/config.kdl", .data = cfg });

    const report = try run(&env.ctx, .{ .store = false });
    defer report.destroy();

    const repository = report.checks[2];
    try std.testing.expectEqual(Kind.repository, repository.kind);
    try std.testing.expectEqual(Status.problem, repository.status);
    try std.testing.expect(std.mem.indexOf(u8, repository.summary, "it has no record of a sync and no metadata that verifies: ") != null);
    const fix = try std.fmt.allocPrint(std.testing.allocator, "mere --root {s} sync", .{env.path});
    defer std.testing.allocator.free(fix);
    try std.testing.expectEqualStrings(fix, repository.fix.?);
    // Without the store check, etc follows.
    try std.testing.expectEqual(Kind.etc, report.checks[3].kind);
}

/// A root as `mere store init --no-defaults` leaves it, without the
/// configuration that leaves out.
fn initRoot(env: anytype) !void {
    const io = path_mod.currentIo();
    try env.tmp.dir.createDirPath(io, "mere/store");
    try env.tmp.dir.createDirPath(io, "mere/profiles/system");
    try env.tmp.dir.createDirPath(io, "mere/gc-roots/profiles");
}

test "a root initialized without defaults is ready; no repository is only a warning" {
    const helpers = @import("test_helpers.zig");
    var env = try helpers.createTestEnv();
    defer {
        env.cleanup();
        std.testing.allocator.destroy(env);
    }
    try initRoot(env);

    const report = try run(&env.ctx, .{});
    defer report.destroy();

    try std.testing.expectEqual(Status.ok, report.checks[0].status);
    try std.testing.expectEqual(Kind.config, report.checks[1].kind);
    try std.testing.expectEqual(Status.info, report.checks[1].status);
    const repository = report.checks[2];
    try std.testing.expectEqual(Kind.repository, repository.kind);
    try std.testing.expectEqual(Status.warning, repository.status);
    // Without a configuration, store init would add the official repository.
    const fix = try std.fmt.allocPrint(std.testing.allocator, "mere --root {s} store init", .{env.path});
    defer std.testing.allocator.free(fix);
    try std.testing.expectEqualStrings(fix, repository.fix.?);
    try std.testing.expectEqual(Status.ok, report.checks[3].status);
    try std.testing.expectEqual(@as(usize, 0), report.count(.problem));
}

test "a local repository that verifies is ok, and a stray store entry is a problem" {
    const helpers = @import("test_helpers.zig");
    const Repository = @import("repository.zig").Repository;
    var env = try helpers.createTestEnv();
    defer {
        env.cleanup();
        std.testing.allocator.destroy(env);
    }
    const ctx = &env.ctx;
    const io = path_mod.currentIo();
    try initRoot(env);
    try env.tmp.dir.writeFile(io, .{ .sub_path = "mere/store/stray", .data = "" });

    // A signed repository the user's keys trust, as package_info's tests
    // make one.
    const repo_dir = try std.fs.path.join(std.testing.allocator, &.{ env.path, "local-repo" });
    defer std.testing.allocator.free(repo_dir);
    try path_mod.ensureDirExists(repo_dir);
    const keypair = try sign.generateKeyPair();
    const key_path = try std.fs.path.join(std.testing.allocator, &.{ repo_dir, "repo.key" });
    defer std.testing.allocator.free(key_path);
    try keypair.secret_key.saveToFile(ctx, key_path);
    ctx.signing_key_path = key_path;
    {
        defer ctx.signing_key_path = null;
        var repo = try Repository.init(ctx, repo_dir, false);
        defer repo.deinit();
        try repo.signDb();
    }
    const keys_dir = try std.fs.path.join(std.testing.allocator, &.{ env.path, ".mere", "keys" });
    defer std.testing.allocator.free(keys_dir);
    try path_mod.ensureDirExists(keys_dir);
    const pub_path = try std.fs.path.join(std.testing.allocator, &.{ keys_dir, "local.pub" });
    defer std.testing.allocator.free(pub_path);
    try keypair.public_key.saveToFile(ctx, pub_path);
    const fingerprint = try keypair.public_key.fingerprint(std.testing.allocator);
    defer std.testing.allocator.free(fingerprint);
    const cfg = try std.fmt.allocPrint(std.testing.allocator,
        \\repo "local" {{
        \\    url "file://{s}"
        \\    trusted-fingerprints "{s}"
        \\}}
        \\
    , .{ repo_dir, fingerprint });
    defer std.testing.allocator.free(cfg);
    try env.tmp.dir.writeFile(io, .{ .sub_path = "mere/config.kdl", .data = cfg });

    const report = try run(ctx, .{});
    defer report.destroy();

    const repository = report.checks[2];
    try std.testing.expectEqual(Kind.repository, repository.kind);
    try std.testing.expectEqualStrings("local", repository.subject.?);
    try std.testing.expectEqual(Status.ok, repository.status);
    try std.testing.expectEqualStrings("its local metadata verifies", repository.summary);
    const store = report.checks[3];
    try std.testing.expectEqual(Kind.store, store.kind);
    try std.testing.expectEqual(Status.problem, store.status);
    try std.testing.expect(std.mem.startsWith(u8, store.summary, "1 issue found: 1 in the store"));
    try std.testing.expectEqual(@as(usize, 1), report.count(.problem));
}

test "a configuration that cannot be loaded is a problem explained by what loading it recorded" {
    const helpers = @import("test_helpers.zig");
    var env = try helpers.createTestEnv();
    defer {
        env.cleanup();
        std.testing.allocator.destroy(env);
    }
    try initRoot(env);
    try env.tmp.dir.writeFile(path_mod.currentIo(), .{ .sub_path = "mere/config.kdl", .data = "repo \"x\" {\n" });
    // Left by something before doctor ran.
    env.ctx.setDiagnosticContext("/stale/subject", "stale detail");

    const report = try run(&env.ctx, .{});
    defer report.destroy();

    const cfg = report.checks[1];
    try std.testing.expectEqual(Kind.config, cfg.kind);
    try std.testing.expectEqual(Status.problem, cfg.status);
    try std.testing.expect(std.mem.indexOf(u8, cfg.summary, "stale") == null);
    try std.testing.expect(std.mem.indexOf(u8, cfg.summary, "config.kdl cannot be loaded: ") != null);
    // Without a configuration there are no repositories or store to check.
    try std.testing.expectEqual(Kind.etc, report.checks[2].kind);
}

test "a repository that names no trusted fingerprints is a configuration problem" {
    const helpers = @import("test_helpers.zig");
    var env = try helpers.createTestEnv();
    defer {
        env.cleanup();
        std.testing.allocator.destroy(env);
    }
    try initRoot(env);
    try env.tmp.dir.writeFile(path_mod.currentIo(), .{ .sub_path = "mere/config.kdl", .data =
        \\repo "bare" {
        \\    url "https://repo.invalid/bare"
        \\}
        \\
    });

    const report = try run(&env.ctx, .{ .store = false });
    defer report.destroy();

    const repository = report.checks[2];
    try std.testing.expectEqualStrings("bare", repository.subject.?);
    try std.testing.expectEqual(Status.problem, repository.status);
    try std.testing.expect(std.mem.indexOf(u8, repository.summary, "names no trusted-fingerprints") != null);
    try std.testing.expect(repository.fix == null);
}

test "a failure that records nothing is not explained by a record an earlier call left" {
    var ctx = Context.init(std.testing.allocator, "/r");
    defer ctx.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var doctor: Doctor = .{ .ctx = &ctx, .a = arena.allocator(), .root_flag = "--root /r ", .now = 0 };

    // A check that succeeded, or turned a failure into an issue, left this.
    ctx.setDiagnosticContext("/stale/subject", "stale detail");
    doctor.fresh();
    try std.testing.expectEqualStrings(errors.getUserFriendlyMessage(error.FileSystem), try doctor.reason(error.FileSystem));

    // What the failing call itself recorded is used, with its subject.
    doctor.fresh();
    ctx.setDiagnosticContext("/etc/x", "failed to read /etc template");
    const expected = try std.fmt.allocPrint(std.testing.allocator, "{s}: failed to read /etc template (/etc/x)", .{errors.getUserFriendlyMessage(error.PermissionDenied)});
    defer std.testing.allocator.free(expected);
    try std.testing.expectEqualStrings(expected, try doctor.reason(error.PermissionDenied));
}

test "the namespaces check warns about what is missing and does not claim what it could not read" {
    var ctx = Context.init(std.testing.allocator, "/");
    defer ctx.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const cases = [_]struct { found: namespace.Capabilities, status: Status, says: []const u8 }{
        .{ .found = .{ .user_namespaces = true, .overlayfs = true }, .status = .ok, .says = "are available" },
        .{ .found = .{ .user_namespaces = false, .overlayfs = true }, .status = .warning, .says = "user namespaces are disabled" },
        .{ .found = .{ .user_namespaces = false, .overlayfs = null }, .status = .warning, .says = "user namespaces are disabled" },
        .{ .found = .{ .user_namespaces = false, .overlayfs = false }, .status = .warning, .says = "overlayfs is not available either" },
        .{ .found = .{ .user_namespaces = true, .overlayfs = false }, .status = .warning, .says = "--no-etc-overlay" },
        .{ .found = .{ .user_namespaces = null, .overlayfs = true }, .status = .info, .says = "user namespace support could not be read" },
        .{ .found = .{ .user_namespaces = true, .overlayfs = null }, .status = .info, .says = "overlayfs support could not be read" },
        .{ .found = .{ .user_namespaces = null, .overlayfs = null }, .status = .info, .says = "neither" },
    };
    for (cases) |case| {
        var doctor: Doctor = .{ .ctx = &ctx, .a = arena.allocator(), .root_flag = "", .now = 0 };
        try doctor.checkNamespaces(case.found);
        const check = doctor.checks.items[0];
        try std.testing.expectEqual(case.status, check.status);
        try std.testing.expect(std.mem.indexOf(u8, check.summary, case.says) != null);
    }
}

test "the store summary counts issues by kind, naming only the kinds found" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const issues = [_]verify.Issue{
        .{ .kind = .store, .path = "a", .message = "m" },
        .{ .kind = .trust, .path = "b", .message = "m" },
        .{ .kind = .store, .path = "c", .message = "m" },
    };
    try std.testing.expectEqualStrings("3 issues found: 2 in the store, 1 about trust", try issueSummary(arena.allocator(), &issues));
    try std.testing.expectEqualStrings("1 issue found: 1 in GC roots", try issueSummary(arena.allocator(), &.{.{ .kind = .gc_roots, .path = "d", .message = "m" }}));
}

test "the etc summary names only the counts that are not zero" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("2 files differ from their defaults and 1 is missing, of 40", try etcSummary(a, 2, 1, 40));
    try std.testing.expectEqualStrings("1 file differs from its default, of 40", try etcSummary(a, 1, 0, 40));
    try std.testing.expectEqualStrings("2 files are missing, of 40", try etcSummary(a, 0, 2, 40));
}
