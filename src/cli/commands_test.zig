// Tests for src/cli/commands/*.zig handlers. This file lives directly under
// src/cli/ (not src/cli/commands/) so it can be a standalone test root: its
// relative imports of commands/*.zig, and their own relative imports of
// ../types.zig etc., all stay within src/cli/'s directory tree. A file
// under src/cli/commands/ can't be compiled as a standalone test root
// itself, since its own "../types.zig" import would escape its module root.

const std = @import("std");
const mere = @import("mere");
const repeat = mere.repeat;
const types = @import("types.zig");
const pin_cmd = @import("commands/pin.zig");
const profile_cmd = @import("commands/profile.zig");
const generation_cmd = @import("commands/generation.zig");
const etc_cmd = @import("commands/etc.zig");
const key_cmd = @import("commands/key.zig");
const service_cmd = @import("commands/service.zig");
const why_cmd = @import("commands/why.zig");
const info_cmd = @import("commands/info.zig");
const history_cmd = @import("commands/history.zig");
const rollback_cmd = @import("commands/rollback.zig");
const explain_cmd = @import("commands/explain.zig");
const doctor_cmd = @import("commands/doctor.zig");
const help_cmd = @import("commands/help.zig");
const topics = @import("topics.zig");
const orientation_view = @import("orientation.zig");
const verify_cmd = @import("commands/verify.zig");
const search_cmd = @import("commands/search.zig");
const payload = @import("payload.zig");
const shell_cmd = @import("commands/shell.zig");
const install_cmd = @import("commands/install.zig");
const upgrade_cmd = @import("commands/upgrade.zig");
const uninstall_cmd = @import("commands/uninstall.zig");
const init_cmd = @import("commands/init.zig");
const gc_cmd = @import("commands/gc.zig");
const cli_mod = @import("cli.zig");
const command = @import("command.zig");
const describe = @import("describe.zig");
const main_mod = @import("main.zig");

const CaptureEmitter = struct {
    emitter: mere.ui.Emitter,
    allocator: std.mem.Allocator,
    lines: std.ArrayList([]const u8) = .empty,
    /// Lines of the command's result, the only output written to stdout.
    result_lines: usize = 0,

    fn init(allocator: std.mem.Allocator) CaptureEmitter {
        return .{ .emitter = .{ .emitFn = onEmit }, .allocator = allocator };
    }

    fn deinit(self: *CaptureEmitter) void {
        for (self.lines.items) |line| self.allocator.free(line);
        self.lines.deinit(self.allocator);
    }

    fn onEmit(emitter: *mere.ui.Emitter, event: mere.ui.Event) void {
        const self: *CaptureEmitter = @fieldParentPtr("emitter", emitter);
        var line: std.ArrayList(u8) = .empty;
        defer line.deinit(self.allocator);
        switch (event.kind) {
            .log_line => line.appendSlice(self.allocator, event.message orelse return) catch return,
            .log_segments => for (event.data.log_segments) |segment| {
                line.appendSlice(self.allocator, segment.text) catch return;
            },
            else => return,
        }
        if (event.result) self.result_lines += 1;
        const owned = line.toOwnedSlice(self.allocator) catch return;
        self.lines.append(self.allocator, owned) catch self.allocator.free(owned);
    }

    fn clear(self: *CaptureEmitter) void {
        for (self.lines.items) |line| self.allocator.free(line);
        self.lines.clearRetainingCapacity();
        self.result_lines = 0;
    }

    fn contains(self: *const CaptureEmitter, needle: []const u8) bool {
        for (self.lines.items) |line| {
            if (std.mem.indexOf(u8, line, needle) != null) return true;
        }
        return false;
    }
};

fn inputFailure(ctx: *mere.Context, _: *const types.ParsedArgs) mere.errors.MereError!types.CommandResult {
    return ctx.fail(mere.errors.MereError.InvalidInput, "recipe.kdl", "invalid package field");
}

fn permissionFailure(ctx: *mere.Context, _: *const types.ParsedArgs) mere.errors.MereError!types.CommandResult {
    return ctx.fail(mere.errors.MereError.PermissionDenied, "/etc/mere", "permission denied writing configuration");
}

fn filesystemFailure(ctx: *mere.Context, _: *const types.ParsedArgs) mere.errors.MereError!types.CommandResult {
    return ctx.fail(mere.errors.MereError.FileSystem, "/mere/store/object", "failed to open store object");
}

fn networkFailure(ctx: *mere.Context, _: *const types.ParsedArgs) mere.errors.MereError!types.CommandResult {
    return ctx.fail(mere.errors.MereError.Network, "https://repo.example/index", "connection timed out");
}

fn integrityFailure(ctx: *mere.Context, _: *const types.ParsedArgs) mere.errors.MereError!types.CommandResult {
    return ctx.fail(mere.errors.MereError.CorruptData, "/tmp/package.mere", "archive hash mismatch");
}

fn resourceFailure(ctx: *mere.Context, _: *const types.ParsedArgs) mere.errors.MereError!types.CommandResult {
    return ctx.fail(mere.errors.MereError.OutOfDisk, "/mere/store", "insufficient space for admission");
}

fn activationFailure(ctx: *mere.Context, _: *const types.ParsedArgs) mere.errors.MereError!types.CommandResult {
    return ctx.fail(mere.errors.MereError.CorruptData, "generation 7", "store content hash mismatch during activation");
}

fn notReadyFailure(ctx: *mere.Context, _: *const types.ParsedArgs) mere.errors.MereError!types.CommandResult {
    return ctx.failWith(mere.errors.MereError.FileSystem, .{ .code = .root_not_initialized, .subject = "/test" }, "this root has not been initialized", .{});
}

fn layeredFailure(ctx: *mere.Context, _: *const types.ParsedArgs) mere.errors.MereError!types.CommandResult {
    const leaf = ctx.failWith(mere.errors.MereError.Network, .{ .subject = "https://repo.example/repo.db", .hint = "check the mirror" }, "connection refused", .{});
    return ctx.addContext(ctx.addContext(leaf, "refreshing repository {s}", .{"main"}), "installing {s}", .{"jq"});
}

fn staleRecordFailure(ctx: *mere.Context, _: *const types.ParsedArgs) mere.errors.MereError!types.CommandResult {
    // A lower layer failed, recorded it, and was recovered from; the command
    // then fails for an unrelated reason that recorded nothing.
    const recovered = ctx.fail(mere.errors.MereError.Network, "https://stale.example", "recovered from");
    std.debug.assert(recovered == mere.errors.MereError.Network);
    return mere.errors.MereError.PermissionDenied;
}

fn unreachableHandler(_: *mere.Context, _: *const types.ParsedArgs) mere.errors.MereError!types.CommandResult {
    return error.Internal;
}

/// Runs `argv` against a small command tree and checks that the usage error
/// names its problem on stderr, offers `suggestion` when given, and writes
/// nothing to stdout.
fn expectUsageError(argv: []const []const u8, message: []const u8, suggestion: ?[]const u8) !void {
    const testing = std.testing;
    var ctx = mere.Context.init(testing.allocator, "/test");
    defer ctx.deinit();
    var capture = CaptureEmitter.init(testing.allocator);
    defer capture.deinit();
    ctx.setEmitter(&capture.emitter);

    const global_flags = [_]types.Flag{
        .{ .name = "verbose", .short = 'v', .description = "", .flag_type = .bool },
        .{ .name = "root", .short = 'r', .description = "", .flag_type = .string, .value_name = "PATH" },
    };
    var cli = cli_mod.CLI.init(testing.allocator, "mere", &global_flags);
    defer cli.deinit();
    var help_buf: std.Io.Writer.Allocating = .init(testing.allocator);
    defer help_buf.deinit();
    cli.help_out = &help_buf.writer;

    var install = command.Command.init(testing.allocator, .{
        .name = "install",
        .description = "Install packages",
        .args = &.{.{ .name = "package", .description = "Package to install" }},
        .flags = &.{
            .{ .name = "dry-run", .description = "", .flag_type = .bool },
            .{ .name = "profile", .short = 'p', .description = "", .flag_type = .string },
            .{ .name = "jobs", .description = "", .flag_type = .int },
        },
    }, unreachableHandler);
    defer install.deinit();
    var profile = command.Command.init(testing.allocator, .{ .name = "profile", .description = "Profiles" }, unreachableHandler);
    defer profile.deinit();
    var list = command.Command.init(testing.allocator, .{ .name = "list", .description = "List profiles" }, unreachableHandler);
    defer list.deinit();
    try profile.addSubcommand(&list);
    try cli.registerCommand(&install);
    try cli.registerCommand(&profile);

    const exit_code = cli.execute(argv, &ctx);
    try testing.expectEqual(@as(u8, 2), exit_code);
    try testing.expectEqual(@as(usize, 0), help_buf.written().len);
    try testing.expectEqual(@as(usize, 0), capture.result_lines);
    try testing.expect(capture.contains(message));
    if (suggestion) |s| {
        const line = try testing.allocator.print("did you mean '{s}'?", .{s});
        defer testing.allocator.free(line);
        try testing.expect(capture.contains(line));
    } else {
        try testing.expect(!capture.contains("did you mean"));
    }
    try testing.expect(capture.contains("--help' for more information."));
}

fn silentFailure(_: *mere.Context, _: *const types.ParsedArgs) mere.errors.MereError!types.CommandResult {
    return .{ .success = false, .exit_code = 1 };
}

test "a failure that reports nothing still prints one error line" {
    const testing = std.testing;
    var ctx = mere.Context.init(testing.allocator, "/test");
    defer ctx.deinit();
    var capture = CaptureEmitter.init(testing.allocator);
    defer capture.deinit();
    ctx.setEmitter(&capture.emitter);

    var cli = cli_mod.CLI.init(testing.allocator, "mere", &.{});
    defer cli.deinit();
    var store = command.Command.init(testing.allocator, .{ .name = "store", .description = "Store" }, unreachableHandler);
    defer store.deinit();
    var check = command.Command.init(testing.allocator, .{ .name = "check", .description = "Check" }, silentFailure);
    defer check.deinit();
    try store.addSubcommand(&check);
    try cli.registerCommand(&store);

    try testing.expectEqual(@as(u8, 1), cli.execute(&.{ "mere", "store", "check" }, &ctx));
    try testing.expectEqual(@as(usize, 1), capture.lines.items.len);
    try testing.expectEqualStrings("error: mere store check failed", capture.lines.items[0]);
}

test "every --dry-run is also -n, and no command reuses a short flag" {
    const testing = std.testing;
    const constructors = [_]*const fn (std.mem.Allocator) anyerror!*command.Command{
        install_cmd.createCommand,
        upgrade_cmd.createCommand,
        uninstall_cmd.createCommand,
        init_cmd.createCommand,
        gc_cmd.createCommand,
    };
    for (constructors) |create| {
        const cmd = try create(testing.allocator);
        defer {
            cmd.deinit();
            testing.allocator.destroy(cmd);
        }
        var seen = std.AutoHashMap(u8, []const u8).init(testing.allocator);
        defer seen.deinit();
        var has_dry_run = false;
        for (cmd.meta.flags) |flag| {
            if (std.mem.eql(u8, flag.name, "dry-run")) {
                has_dry_run = true;
                try testing.expectEqual(@as(?u8, 'n'), flag.short);
            }
            if (flag.short) |short| {
                if (seen.get(short)) |other| {
                    std.debug.print("{s}: -{c} is both --{s} and --{s}\n", .{ cmd.meta.name, short, other, flag.name });
                    return error.TestUnexpectedResult;
                }
                try seen.put(short, flag.name);
            }
        }
        try testing.expect(has_dry_run);
    }
}

test "usage errors name the problem on stderr and keep stdout empty" {
    try expectUsageError(&.{ "mere", "install", "--bogus", "foo" }, "unknown option '--bogus'", null);
    try expectUsageError(&.{ "mere", "install", "--dry-rum", "foo" }, "unknown option '--dry-rum'", "--dry-run");
    try expectUsageError(&.{ "mere", "install", "--verbos", "foo" }, "unknown option '--verbos'", "--verbose");
    try expectUsageError(&.{ "mere", "install", "-x", "foo" }, "unknown option '-x'", null);
    try expectUsageError(&.{ "mere", "install", "-p" }, "option '-p' needs a value", null);
    try expectUsageError(&.{ "mere", "install", "--profile" }, "option '--profile' needs a value", null);
    try expectUsageError(&.{ "mere", "install", "--dry-run=yes", "foo" }, "option '--dry-run' does not take a value", null);
    try expectUsageError(&.{ "mere", "install", "--jobs", "many", "foo" }, "option '--jobs' expects a whole number, got 'many'", null);
    try expectUsageError(&.{ "mere", "install" }, "missing required argument <package>", null);
    try expectUsageError(&.{ "mere", "install" }, "Usage: mere install <package> [options]", null);
    try expectUsageError(&.{ "mere", "isntall", "foo" }, "unknown command 'isntall'", "install");
    try expectUsageError(&.{ "mere", "isntall", "--bogus" }, "unknown command 'isntall'", "install");
    try expectUsageError(&.{ "mere", "frobnicate" }, "unknown command 'frobnicate'", null);
    try expectUsageError(&.{ "mere", "profile", "lst" }, "unknown command 'lst' for 'mere profile'", "list");
    try expectUsageError(&.{ "mere", "--bogus", "install" }, "unknown option '--bogus'", null);
    try expectUsageError(&.{ "mere", "--verbos", "install" }, "unknown option '--verbos'", "--verbose");
    try expectUsageError(&.{ "mere", "--root" }, "option '--root' needs a value", null);
    try expectUsageError(&.{ "mere", "--root", "/srv", "--verbos", "install" }, "unknown option '--verbos'", "--verbose");
}

fn expectCommandFailure(
    handler: command.CommandHandler,
    expected_exit: u8,
    expected_subject: []const u8,
    expected_details: []const u8,
) !void {
    var ctx = mere.Context.init(std.testing.allocator, "/test");
    defer ctx.deinit();
    var capture = CaptureEmitter.init(std.testing.allocator);
    defer capture.deinit();
    ctx.setEmitter(&capture.emitter);

    var cli = cli_mod.CLI.init(std.testing.allocator, "mere", &.{});
    defer cli.deinit();
    var probe = command.Command.init(std.testing.allocator, .{
        .name = "probe",
        .description = "exercise the final command boundary",
    }, handler);
    defer probe.deinit();
    try cli.registerCommand(&probe);

    const exit_code = cli.execute(&.{ "mere", "probe" }, &ctx);
    try std.testing.expectEqual(expected_exit, exit_code);
    try std.testing.expect(capture.contains(expected_subject));
    try std.testing.expect(capture.contains(expected_details));
}

fn answeringHandler(_: *mere.Context, _: *const types.ParsedArgs) mere.errors.MereError!types.CommandResult {
    return types.CommandResult.createSuccess("the answer");
}

fn refusingHandler(_: *mere.Context, _: *const types.ParsedArgs) mere.errors.MereError!types.CommandResult {
    return .{ .success = false, .exit_code = 1, .message = "the refusal" };
}

test "a command's message is its result on success and goes to stderr on failure" {
    const cases = [_]struct { handler: command.CommandHandler, text: []const u8, results: usize, exit: u8 }{
        .{ .handler = answeringHandler, .text = "the answer", .results = 1, .exit = 0 },
        .{ .handler = refusingHandler, .text = "the refusal", .results = 0, .exit = 1 },
    };
    for (cases) |case| {
        var ctx = mere.Context.init(std.testing.allocator, "/test");
        defer ctx.deinit();
        var capture = CaptureEmitter.init(std.testing.allocator);
        defer capture.deinit();
        ctx.setEmitter(&capture.emitter);

        var cli = cli_mod.CLI.init(std.testing.allocator, "mere", &.{});
        defer cli.deinit();
        var probe = command.Command.init(std.testing.allocator, .{ .name = "probe", .description = "report something" }, case.handler);
        defer probe.deinit();
        try cli.registerCommand(&probe);

        try std.testing.expectEqual(case.exit, cli.execute(&.{ "mere", "probe" }, &ctx));
        try std.testing.expect(capture.contains(case.text));
        try std.testing.expectEqual(case.results, capture.result_lines);
    }
}

const json_test_flags = [_]types.Flag{
    .{ .name = "json", .description = "", .flag_type = .bool },
    .{ .name = "root", .short = 'r', .description = "", .flag_type = .string, .value_name = "PATH" },
};

/// The document a `--json` run wrote, checked to be exactly one line.
const JsonRun = struct {
    exit: u8,
    parsed: std.json.Parsed(std.json.Value),
    /// Lines the emitter would have written to stdout.
    result_lines: usize,
    /// stderr got an error line.
    error_line: bool,

    fn deinit(self: *JsonRun) void {
        self.parsed.deinit();
    }

    fn get(self: *const JsonRun, key: []const u8) std.json.Value {
        return self.parsed.value.object.get(key).?;
    }

    fn err(self: *const JsonRun, key: []const u8) std.json.Value {
        return self.get("error").object.get(key).?;
    }
};

fn runJson(argv: []const []const u8, meta: command.CommandMeta, handler: command.CommandHandler) !JsonRun {
    return runJsonAt("/test", argv, meta, handler);
}

fn runJsonAt(root: []const u8, argv: []const []const u8, meta: command.CommandMeta, handler: command.CommandHandler) !JsonRun {
    const testing = std.testing;
    var ctx = mere.Context.init(testing.allocator, root);
    defer ctx.deinit();
    var capture = CaptureEmitter.init(testing.allocator);
    defer capture.deinit();
    ctx.setEmitter(&capture.emitter);

    var cli = cli_mod.CLI.init(testing.allocator, "mere", &json_test_flags);
    defer cli.deinit();
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    cli.result_out = &out.writer;
    var probe = command.Command.init(testing.allocator, meta, handler);
    defer probe.deinit();
    try cli.registerCommand(&probe);

    const exit = cli.execute(argv, &ctx);
    const text = out.written();
    try testing.expect(text.len > 1 and text[text.len - 1] == '\n');
    try testing.expect(std.mem.indexOfScalar(u8, text[0 .. text.len - 1], '\n') == null);
    var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, text, .{ .allocate = .alloc_always });
    errdefer parsed.deinit();
    const doc = parsed.value.object;
    try testing.expectEqual(@as(i64, payload.json_schema_version), doc.get("schema_version").?.integer);
    // A failure's document carries the process's exit status.
    try testing.expectEqual(exit == 0, doc.get("ok").?.bool);
    if (exit != 0) try testing.expectEqual(@as(i64, exit), doc.get("exit").?.integer);
    return .{
        .exit = exit,
        .parsed = parsed,
        .result_lines = capture.result_lines,
        .error_line = for (capture.lines.items) |line| {
            if (std.mem.startsWith(u8, line, "error: ")) break true;
        } else false,
    };
}

fn noProfilesHandler(_: *mere.Context, _: *const types.ParsedArgs) mere.errors.MereError!types.CommandResult {
    return .{ .payload = .{ .profiles = null } };
}

test "--json writes a command's result as one document on stdout" {
    const testing = std.testing;
    const meta: command.CommandMeta = .{ .name = "probe", .description = "d", .result = .profiles };
    for ([_][]const []const u8{
        &.{ "mere", "--json", "probe" },
        &.{ "mere", "probe", "--json" },
    }) |argv| {
        var run = try runJson(argv, meta, noProfilesHandler);
        defer run.deinit();
        try testing.expectEqual(@as(u8, 0), run.exit);
        try testing.expectEqualStrings("probe", run.get("command").string);
        // A missing profiles directory is an empty list, not null.
        try testing.expectEqual(@as(usize, 0), run.get("result").object.get("profiles").?.array.items.len);
        try testing.expectEqual(@as(usize, 0), run.result_lines);
    }
}

test "--json writes a failure's parts as the document's error" {
    const testing = std.testing;
    const meta: command.CommandMeta = .{ .name = "probe", .description = "d", .result = .profiles };

    var layered = try runJson(&.{ "mere", "--json", "probe" }, meta, layeredFailure);
    defer layered.deinit();
    try testing.expectEqual(@as(u8, 5), layered.exit);
    try testing.expectEqualStrings("probe", layered.get("command").string);
    try testing.expectEqualStrings("network", layered.err("code").string);
    try testing.expectEqualStrings("transient", layered.err("class").string);
    try testing.expectEqualStrings("https://repo.example/repo.db", layered.err("subject").string);
    try testing.expectEqualStrings("connection refused", layered.err("detail").string);
    try testing.expectEqualStrings("check the mirror", layered.err("hint").string);
    const frames = layered.err("frames").array.items;
    try testing.expectEqual(@as(usize, 2), frames.len);
    try testing.expectEqualStrings("refreshing repository main", frames[0].string);
    try testing.expectEqualStrings("installing jq", frames[1].string);

    // A handler's own failure has no code; its exit status gives the class.
    var refusal = try runJson(&.{ "mere", "--json", "probe" }, meta, refusingHandler);
    defer refusal.deinit();
    try testing.expectEqual(@as(u8, 1), refusal.exit);
    try testing.expectEqualStrings("failed", refusal.err("code").string);
    try testing.expectEqualStrings("failed", refusal.err("class").string);
    try testing.expectEqualStrings("the refusal", refusal.err("message").string);
    try testing.expect(refusal.err("subject") == .null);
    try testing.expect(refusal.err("hint") == .null);
    try testing.expectEqual(@as(usize, 0), refusal.err("frames").array.items.len);
}

test "--json is refused before a command without a result runs" {
    const testing = std.testing;
    // The handler would fail with an internal error if it ran.
    var run = try runJson(&.{ "mere", "--json", "probe" }, .{ .name = "probe", .description = "d" }, unreachableHandler);
    defer run.deinit();
    try testing.expectEqual(@as(u8, 2), run.exit);
    try testing.expectEqualStrings("json_unsupported", run.err("code").string);
    try testing.expectEqualStrings("usage", run.err("class").string);
    try testing.expectEqualStrings("--json is not supported by mere probe", run.err("message").string);

    var help = try runJson(&.{ "mere", "--json", "probe", "--help" }, .{ .name = "probe", .description = "d", .result = .profiles }, unreachableHandler);
    defer help.deinit();
    try testing.expectEqualStrings("json_unsupported", help.err("code").string);
}

test "--json reports an invocation that fails before any handler as a document" {
    const testing = std.testing;
    const meta: command.CommandMeta = .{
        .name = "probe",
        .description = "d",
        .args = &.{.{ .name = "thing", .description = "" }},
        .result = .profiles,
    };
    const cases = [_]struct { argv: []const []const u8, message: []const u8, command: ?[]const u8 }{
        .{ .argv = &.{ "mere", "--json", "probe" }, .message = "missing required argument <thing>", .command = "probe" },
        .{ .argv = &.{ "mere", "--json", "probe", "--bogus", "x" }, .message = "unknown option '--bogus'", .command = "probe" },
        .{ .argv = &.{ "mere", "--json", "porbe" }, .message = "unknown command 'porbe'", .command = null },
        .{ .argv = &.{ "mere", "--json" }, .message = "missing command", .command = null },
    };
    for (cases) |case| {
        var run = try runJson(case.argv, meta, unreachableHandler);
        defer run.deinit();
        try testing.expectEqual(@as(u8, 2), run.exit);
        try testing.expectEqualStrings("invalid_input", run.err("code").string);
        try testing.expectEqualStrings("usage", run.err("class").string);
        try testing.expectEqualStrings(case.message, run.err("message").string);
        if (case.command) |name| {
            try testing.expectEqualStrings(name, run.get("command").string);
        } else {
            try testing.expect(run.get("command") == .null);
        }
    }
}

test "a failure in setting up is a document under --json and nothing on stdout without it" {
    const testing = std.testing;
    var ctx = mere.Context.init(testing.allocator, "/test");
    defer ctx.deinit();
    var capture = CaptureEmitter.init(testing.allocator);
    defer capture.deinit();
    ctx.setEmitter(&capture.emitter);

    var plain: std.Io.Writer.Allocating = .init(testing.allocator);
    defer plain.deinit();
    const plain_exit = cli_mod.CLI.reportSetupFailure(&ctx, &.{ "mere", "--root", "r", "search", "x" }, &plain.writer, error.OutOfMemory, "cannot set up");
    try testing.expectEqual(@as(u8, 12), plain_exit);
    try testing.expectEqual(@as(usize, 0), plain.written().len);
    // Never silent: the error line goes to stderr with or without --json.
    try testing.expect(capture.contains("error: cannot set up: "));
    capture.clear();

    // A document that cannot be written exits 1, and says so on stderr.
    var failing: std.Io.Writer = .failing;
    try testing.expectEqual(@as(u8, 1), cli_mod.CLI.reportSetupFailure(&ctx, &.{ "mere", "--json", "search", "x" }, &failing, error.OutOfMemory, "cannot set up"));
    try testing.expect(capture.contains("error: cannot set up: "));
    try testing.expect(capture.contains("error: cannot write to stdout"));
    capture.clear();

    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    const exit = cli_mod.CLI.reportSetupFailure(&ctx, &.{ "mere", "--root", "r", "search", "x", "--json" }, &out.writer, error.OutOfMemory, "cannot set up");
    try testing.expectEqual(plain_exit, exit);
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, out.written(), .{});
    defer parsed.deinit();
    const doc = parsed.value.object;
    try testing.expect(!doc.get("ok").?.bool);
    try testing.expect(doc.get("command").? == .null);
    try testing.expectEqual(@as(i64, 12), doc.get("exit").?.integer);
    const failure = doc.get("error").?.object;
    try testing.expectEqualStrings("resources", failure.get("code").?.string);
    try testing.expectEqualStrings("cannot set up", failure.get("message").?.string);
    try testing.expectEqualStrings(mere.errors.getUserFriendlyMessage(error.OutOfMemory), failure.get("detail").?.string);
    try testing.expect(capture.contains("error: cannot set up: "));
}

fn failureWithPayload(_: *mere.Context, _: *const types.ParsedArgs) mere.errors.MereError!types.CommandResult {
    return .{ .success = false, .exit_code = 1, .payload = .{ .profiles = null } };
}

test "--json writes a failure's report beside its error, and the error line" {
    const testing = std.testing;
    {
        // The payload is the command's declared result: a report, such as a
        // verification with issues, written as the document's result.
        var run = try runJson(&.{ "mere", "--json", "probe" }, .{ .name = "probe", .description = "d", .result = .profiles }, failureWithPayload);
        defer run.deinit();
        try testing.expectEqual(@as(u8, 1), run.exit);
        try testing.expect(!run.get("ok").bool);
        try testing.expectEqualStrings("failed", run.err("code").string);
        try testing.expectEqual(@as(usize, 0), run.get("result").object.get("profiles").?.array.items.len);
        try testing.expect(run.error_line);
    }
    {
        // Any other payload is not written.
        var run = try runJson(&.{ "mere", "--json", "probe" }, .{ .name = "probe", .description = "d", .result = .search_hits }, failureWithPayload);
        defer run.deinit();
        try testing.expectEqual(@as(u8, 1), run.exit);
        try testing.expect(run.parsed.value.object.get("result") == null);
        try testing.expect(run.error_line);
    }
}

test "--json never writes an empty result for a command that returned none" {
    const testing = std.testing;
    var run = try runJson(&.{ "mere", "--json", "probe" }, .{ .name = "probe", .description = "d", .result = .profiles }, answeringHandler);
    defer run.deinit();
    try testing.expectEqual(@as(u8, 1), run.exit);
    try testing.expectEqualStrings("internal", run.err("code").string);
}

test "describe writes the same description with and without --json" {
    const testing = std.testing;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cli = cli_mod.CLI.init(a, "mere", &json_test_flags);
    var root = command.Command.init(a, .{ .name = "mere", .description = "root" }, unreachableHandler);
    try main_mod.registerCommands(a, &cli, &root);
    cli.setRootCommand(&root);
    describe.setSurface("mere", &json_test_flags, &root);
    defer describe.clearSurface();

    var ctx = mere.Context.init(testing.allocator, "/test");
    defer ctx.deinit();
    var capture = CaptureEmitter.init(testing.allocator);
    defer capture.deinit();
    ctx.setEmitter(&capture.emitter);

    var outputs: [2]std.json.Parsed(std.json.Value) = undefined;
    for ([_][]const []const u8{ &.{ "mere", "describe" }, &.{ "mere", "--json", "describe" } }, &outputs) |argv, *parsed| {
        var out: std.Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        cli.result_out = &out.writer;
        try testing.expectEqual(@as(u8, 0), cli.execute(argv, &ctx));
        parsed.* = try std.json.parseFromSlice(std.json.Value, testing.allocator, out.written(), .{ .allocate = .alloc_always });
    }
    defer for (&outputs) |*parsed| parsed.deinit();

    const wrapped = outputs[1].value.object;
    try testing.expect(wrapped.get("ok").?.bool);
    try testing.expectEqualStrings("describe", wrapped.get("command").?.string);
    const plain = outputs[0].value.object;
    const inner = wrapped.get("result").?.object;
    try testing.expectEqual(plain.count(), inner.count());
    try testing.expectEqual(plain.get("commands").?.array.items.len, inner.get("commands").?.array.items.len);
    try testing.expect(plain.get("results") != null);
}

fn collectResults(cmd: *const command.Command, seen: *std.EnumSet(payload.Tag)) void {
    if (cmd.meta.result) |tag| seen.insert(tag);
    var it = cmd.subcommands.valueIterator();
    while (it.next()) |child| collectResults(child.*, seen);
}

test "every --json result is one some command returns" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cli = cli_mod.CLI.init(a, "mere", &.{});
    var root = command.Command.init(a, .{ .name = "mere", .description = "root" }, unreachableHandler);
    try main_mod.registerCommands(a, &cli, &root);

    var seen: std.EnumSet(payload.Tag) = .empty;
    collectResults(&root, &seen);
    const all: std.EnumSet(payload.Tag) = .full;
    var it = all.iterator();
    while (it.next()) |tag| {
        if (!seen.contains(tag)) {
            std.debug.print("no command declares the result {s}\n", .{@tagName(tag)});
            return error.TestUnexpectedResult;
        }
    }
}

/// Check each example of `cmd` and its subcommands against `cli`; count them.
fn checkExamples(cli: *cli_mod.CLI, cmd: *const command.Command, count: *usize) !void {
    const testing = std.testing;
    for (cmd.meta.examples) |example| {
        count.* += 1;
        errdefer std.debug.print("example of '{s}': {s}\n", .{ cmd.meta.name, example.command });
        try testing.expect(example.description.len > 0);
        // Pasteable as it is: plain words, no quoting or shell syntax.
        try testing.expect(std.mem.indexOfAny(u8, example.command, "'\"\\$`|;&<>*\t\n") == null);
        try testing.expect(std.mem.indexOf(u8, example.command, "  ") == null);
        var words: std.ArrayList([]const u8) = .empty;
        defer words.deinit(testing.allocator);
        var it = std.mem.splitScalar(u8, example.command, ' ');
        while (it.next()) |word| try words.append(testing.allocator, word);
        try testing.expectEqualStrings("mere", words.items[0]);
        // It names this command, and `execute` would accept it as written.
        try testing.expectEqual(cmd, try cli.check(words.items));
    }
    // A command that can preview a change shows the preview first.
    const previews = for (cmd.meta.flags) |flag| {
        if (std.mem.eql(u8, flag.name, "dry-run")) break true;
    } else false;
    if (previews and cmd.meta.examples.len > 0) {
        const first = cmd.meta.examples[0].command;
        errdefer std.debug.print("the first example of '{s}' is not a preview: {s}\n", .{ cmd.meta.name, first });
        var words = std.mem.splitScalar(u8, first, ' ');
        const preview = while (words.next()) |word| {
            if (std.mem.eql(u8, word, "--")) break false;
            if (std.mem.eql(u8, word, "-n") or std.mem.eql(u8, word, "--dry-run")) break true;
        } else false;
        try testing.expect(preview);
    }
    var children = cmd.subcommands.valueIterator();
    while (children.next()) |child| try checkExamples(cli, child.*, count);
}

test "every example in help and describe is an invocation of its own command" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cli = cli_mod.CLI.init(a, "mere", &main_mod.global_flags);
    var root = command.Command.init(a, .{ .name = "mere", .description = "root" }, unreachableHandler);
    try main_mod.registerCommands(a, &cli, &root);
    cli.setRootCommand(&root);

    var count: usize = 0;
    try checkExamples(&cli, &root, &count);
    try std.testing.expect(count > 0);

    // What check refuses: an unknown flag, a missing argument, --json on a
    // command without a result, and a group without its subcommand.
    for ([_][]const []const u8{
        &.{ "mere", "install", "--frobnicate", "jq" },
        &.{ "mere", "install" },
        &.{ "mere", "--json", "sync" },
        &.{ "mere", "store" },
        &.{ "mere", "nonesuch" },
    }) |argv| try std.testing.expectError(error.InvalidInput, cli.check(argv));
}

test "help lists a command's examples after its options" {
    const testing = std.testing;
    var ctx = mere.Context.init(testing.allocator, "/test");
    defer ctx.deinit();
    var capture = CaptureEmitter.init(testing.allocator);
    defer capture.deinit();
    ctx.setEmitter(&capture.emitter);
    var cli = cli_mod.CLI.init(testing.allocator, "mere", &.{});
    defer cli.deinit();
    var help_buf: std.Io.Writer.Allocating = .init(testing.allocator);
    defer help_buf.deinit();
    cli.help_out = &help_buf.writer;
    var probe = command.Command.init(testing.allocator, .{
        .name = "probe",
        .description = "Probe things",
        .flags = &.{.{ .name = "dry-run", .short = 'n', .description = "Preview", .flag_type = .bool }},
        .examples = &.{
            .{ .command = "mere probe -n", .description = "Preview probing" },
            .{ .command = "mere probe", .description = "Probe" },
        },
    }, unreachableHandler);
    defer probe.deinit();
    try cli.registerCommand(&probe);

    var plain = command.Command.init(testing.allocator, .{ .name = "plain", .description = "No examples" }, unreachableHandler);
    defer plain.deinit();
    try cli.registerCommand(&plain);

    // Examples are the last section.
    try testing.expectEqual(@as(u8, 0), cli.execute(&.{ "mere", "probe", "--help" }, &ctx));
    const help = help_buf.written();
    try testing.expect(std.mem.endsWith(u8, help, "\nExamples:\n  Preview probing:\n    mere probe -n\n  Probe:\n    mere probe\n"));
    try testing.expect(std.mem.indexOf(u8, help, "Options:") != null);

    // A command without examples has no such section.
    help_buf.clearRetainingCapacity();
    try testing.expectEqual(@as(u8, 0), cli.execute(&.{ "mere", "plain", "--help" }, &ctx));
    try testing.expect(std.mem.indexOf(u8, help_buf.written(), "Examples:") == null);
}

/// `data` as its `--json` view, parsed back.
fn viewOf(data: *const payload.Payload) !std.json.Parsed(std.json.Value) {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    try payload.writeJson(arena.allocator(), data, &jw);
    return std.json.parseFromSlice(std.json.Value, std.testing.allocator, out.written(), .{ .allocate = .alloc_always });
}

fn makeArgs(positional: []const []const u8) !types.ParsedArgs {
    var parsed = types.ParsedArgs.init(std.testing.allocator);
    parsed.positional = try std.testing.allocator.dupe([]const u8, positional);
    return parsed;
}

test "final command boundary preserves category and diagnostics for representative failures" {
    try expectCommandFailure(inputFailure, 2, "recipe.kdl", "invalid package field");
    try expectCommandFailure(permissionFailure, 13, "/etc/mere", "permission denied writing configuration");
    try expectCommandFailure(filesystemFailure, 1, "/mere/store/object", "failed to open store object");
    try expectCommandFailure(networkFailure, 5, "https://repo.example/index", "connection timed out");
    try expectCommandFailure(integrityFailure, 4, "/tmp/package.mere", "archive hash mismatch");
    try expectCommandFailure(resourceFailure, 12, "/mere/store", "insufficient space for admission");
    try expectCommandFailure(activationFailure, 4, "generation 7", "store content hash mismatch during activation");
    try expectCommandFailure(notReadyFailure, 6, "this root has not been initialized", "fix: mere --root /test store init");
}

test "final command boundary shows each layer's context and the leaf's hint" {
    try expectCommandFailure(layeredFailure, 5, "https://repo.example/repo.db", "connection refused");
    try expectCommandFailure(layeredFailure, 5, "while refreshing repository main", "while installing jq");
    try expectCommandFailure(layeredFailure, 5, "fix: check the mirror", "fix: check the mirror");
}

test "final command boundary leaves out a record made for a different error" {
    var ctx = mere.Context.init(std.testing.allocator, "/test");
    defer ctx.deinit();
    var capture = CaptureEmitter.init(std.testing.allocator);
    defer capture.deinit();
    ctx.setEmitter(&capture.emitter);
    var cli = cli_mod.CLI.init(std.testing.allocator, "mere", &.{});
    defer cli.deinit();
    var probe = command.Command.init(std.testing.allocator, .{ .name = "probe", .description = "stale record" }, staleRecordFailure);
    defer probe.deinit();
    try cli.registerCommand(&probe);

    try std.testing.expectEqual(@as(u8, 13), cli.execute(&.{ "mere", "probe" }, &ctx));
    try std.testing.expect(capture.contains("permission denied"));
    try std.testing.expect(!capture.contains("stale.example"));
}

test "pin add fails without ever touching gc-roots when the store lock can't be acquired" {
    const testing = std.testing;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_path_len = try tmp.dir.realPath(mere.path.currentIo(), &path_buf);
    const root_path = path_buf[0..root_path_len];

    var ctx = mere.Context.init(testing.allocator, root_path);
    defer ctx.deinit();

    // A real, valid store path: if pin.create() were ever reached, this
    // would successfully validate and get pinned. This is what makes the
    // test discriminate the lock failure from a legitimate one.
    const store_dir = try std.fs.path.join(testing.allocator, &.{ root_path, "mere", "store" });
    defer testing.allocator.free(store_dir);
    const store_path = try std.fs.path.join(testing.allocator, &.{ store_dir, repeat("a", 64) ++ "-demo-1.0.0" });
    defer testing.allocator.free(store_path);
    try std.Io.Dir.cwd().createDirPath(mere.path.currentIo(), store_path);

    // mere/.lock is a dangling symlink into a missing directory, so the
    // store-lock file can be neither opened nor created (even as root), and
    // the lock fails before pin.create ever runs. A directory at that path no
    // longer works: lock files are opened read-only, which succeeds for one.
    const mere_dir = try std.fs.path.join(testing.allocator, &.{ root_path, "mere" });
    defer testing.allocator.free(mere_dir);
    var mere_handle = try mere.path.makePathAndOpenDir(mere_dir);
    defer mere_handle.close(mere.path.currentIo());
    try mere_handle.symLink(mere.path.currentIo(), "missing-dir/lock", ".lock", .{});

    var args = try makeArgs(&.{store_path});
    defer args.deinit();

    const result = try pin_cmd.handleAdd(&ctx, &args);
    defer if (result.message) |m| testing.allocator.free(m);

    // Without the store-lock fix, pin.create() would run and this add
    // would legitimately succeed (the store path is real and unpinned).
    try testing.expect(!result.success);
    const lock_path = try std.fs.path.join(testing.allocator, &.{ mere_dir, ".lock" });
    defer testing.allocator.free(lock_path);
    try testing.expectEqualStrings(lock_path, result.failure.?.subject.?);
    try testing.expectEqualStrings("the store lock could not be taken: FileNotFound", result.failure.?.detail.?);

    // Confirm gc-roots was never created: pin.create() never ran because
    // the store lock was never acquired.
    const gc_roots_dir = try std.fs.path.join(testing.allocator, &.{ mere_dir, "gc-roots" });
    defer testing.allocator.free(gc_roots_dir);
    try testing.expectError(error.FileNotFound, std.Io.Dir.accessAbsolute(mere.path.currentIo(), gc_roots_dir, .{}));
}

fn writeProfileManifest(
    ctx: *mere.Context,
    profile_path: []const u8,
    generation: ?u32,
    packages: []const struct { name: []const u8, version: []const u8, release: u32 },
) !void {
    var profile_dir = try mere.path.makePathAndOpenDir(profile_path);
    profile_dir.close(mere.path.currentIo());

    var manifest = if (generation) |number|
        mere.generation.GenerationManifest.init(ctx.allocator, number)
    else
        mere.generation.GenerationManifest.initRoot(ctx.allocator);
    defer manifest.deinit();

    for (packages) |pkg| {
        const store_path = try ctx.allocator.print("/mere/store/{s}-{s}-{s}", .{ repeat("a", 64), pkg.name, pkg.version });
        defer ctx.allocator.free(store_path);
        try manifest.addPackage(pkg.name, pkg.version, pkg.release, "x86_64", store_path, repeat("a", 64));
    }
    try mere.generation.writeManifest(ctx, profile_path, &manifest);
}

test "profile packages lists the active system generation deterministically" {
    const testing = std.testing;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(mere.path.currentIo(), &path_buf);
    var ctx = mere.Context.init(testing.allocator, path_buf[0..root_len]);
    defer ctx.deinit();

    const profile_dir = try std.fs.path.join(testing.allocator, &.{ ctx.root_path, "mere", "profiles", "system" });
    defer testing.allocator.free(profile_dir);
    const gen_path = try std.fs.path.join(testing.allocator, &.{ profile_dir, "gen-2" });
    defer testing.allocator.free(gen_path);
    try writeProfileManifest(&ctx, gen_path, 2, &.{
        .{ .name = "zlib", .version = "1.3.1", .release = 2 },
        .{ .name = "busybox", .version = "1.36.1", .release = 4 },
    });
    var profile_handle = try std.Io.Dir.openDirAbsolute(mere.path.currentIo(), profile_dir, .{});
    defer profile_handle.close(mere.path.currentIo());
    try profile_handle.symLink(mere.path.currentIo(), "gen-2", mere.generation.CURRENT_SYMLINK, .{});

    var args = types.ParsedArgs.init(testing.allocator);
    defer args.deinit();
    const result = try profile_cmd.handlePackages(&ctx, &args);
    defer if (result.message) |message| testing.allocator.free(message);

    try testing.expect(result.success);
    try testing.expectEqualStrings(
        "Packages in profile 'system' (gen-2):\n  busybox 1.36.1-4\n  zlib 1.3.1-2\n",
        result.message.?,
    );
}

test "profile packages reads a named profile's active root" {
    const testing = std.testing;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(mere.path.currentIo(), &path_buf);
    var ctx = mere.Context.init(testing.allocator, path_buf[0..root_len]);
    defer ctx.deinit();

    const root_path = try std.fs.path.join(testing.allocator, &.{ ctx.root_path, "mere", "profiles", "tools", "root" });
    defer testing.allocator.free(root_path);
    try writeProfileManifest(&ctx, root_path, null, &.{
        .{ .name = "git", .version = "2.51.0", .release = 1 },
    });

    var args = types.ParsedArgs.init(testing.allocator);
    defer args.deinit();
    try args.flags.put("profile", .{ .string = "tools" });
    const result = try profile_cmd.handlePackages(&ctx, &args);
    defer if (result.message) |message| testing.allocator.free(message);

    try testing.expect(result.success);
    try testing.expectEqualStrings("Packages in profile 'tools':\n  git 2.51.0-1\n", result.message.?);
}

test "profile packages distinguishes missing and empty active state" {
    const testing = std.testing;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(mere.path.currentIo(), &path_buf);
    var ctx = mere.Context.init(testing.allocator, path_buf[0..root_len]);
    defer ctx.deinit();
    var args = types.ParsedArgs.init(testing.allocator);
    defer args.deinit();

    const profile_dir = try std.fs.path.join(testing.allocator, &.{ ctx.root_path, "mere", "profiles", "system" });
    defer testing.allocator.free(profile_dir);
    try mere.path.ensureDirExists(profile_dir);
    const missing = try profile_cmd.handlePackages(&ctx, &args);
    defer if (missing.message) |message| testing.allocator.free(message);
    try testing.expect(missing.success);
    try testing.expectEqualStrings("Profile 'system' has no active generation", missing.message.?);

    const gen_path = try std.fs.path.join(testing.allocator, &.{ profile_dir, "gen-1" });
    defer testing.allocator.free(gen_path);
    try writeProfileManifest(&ctx, gen_path, 1, &.{});
    var profile_handle = try std.Io.Dir.openDirAbsolute(mere.path.currentIo(), profile_dir, .{});
    defer profile_handle.close(mere.path.currentIo());
    try profile_handle.symLink(mere.path.currentIo(), "gen-1", mere.generation.CURRENT_SYMLINK, .{});

    const empty = try profile_cmd.handlePackages(&ctx, &args);
    defer if (empty.message) |message| testing.allocator.free(message);
    try testing.expectEqualStrings("Packages in profile 'system' (gen-1):\n  (none)\n", empty.message.?);
}

test "profile packages rejects missing profiles and accepts existing empty profiles" {
    const testing = std.testing;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(mere.path.currentIo(), &path_buf);
    var ctx = mere.Context.init(testing.allocator, path_buf[0..root_len]);
    defer ctx.deinit();
    var args = types.ParsedArgs.init(testing.allocator);
    defer args.deinit();

    for ([_][]const u8{ "system", "tools" }) |name| {
        try args.flags.put("profile", .{ .string = name });
        const profile_dir = try std.fs.path.join(testing.allocator, &.{ ctx.root_path, "mere", "profiles", name });
        defer testing.allocator.free(profile_dir);
        const missing = try profile_cmd.handlePackages(&ctx, &args);
        defer if (missing.message) |message| testing.allocator.free(message);
        try testing.expect(!missing.success);
        try testing.expectEqual(@as(u8, 2), missing.exit_code);
        try testing.expect(std.mem.indexOf(u8, missing.message.?, "profile does not exist") != null);
        try testing.expect(std.mem.indexOf(u8, missing.message.?, profile_dir) != null);
        try testing.expectError(error.FileNotFound, mere.path.openExistingDir(profile_dir));

        try mere.path.ensureDirExists(profile_dir);
        const empty = try profile_cmd.handlePackages(&ctx, &args);
        defer if (empty.message) |message| testing.allocator.free(message);
        try testing.expect(empty.success);
        try testing.expectEqual(@as(u8, 0), empty.exit_code);
        const expected = if (std.mem.eql(u8, name, "system"))
            "Profile 'system' has no active generation"
        else
            "Profile 'tools' has no active realized state";
        try testing.expectEqualStrings(expected, empty.message.?);
    }
}

fn expectDryRunCommandUnchanged(
    ctx: *mere.Context,
    capture: *CaptureEmitter,
    handler: *const fn (*mere.Context, *const types.ParsedArgs) mere.errors.MereError!types.CommandResult,
    positional: []const []const u8,
    profile_name: ?[]const u8,
) !*payload.Change {
    const testing = std.testing;
    var args = try makeArgs(positional);
    defer args.deinit();
    try args.flags.put("dry-run", .{ .bool = true });
    if (profile_name) |name| try args.flags.put("profile", .{ .string = name });

    var before = try mere.install.test_support.StateSnapshot.capture(testing.allocator, ctx.root_path);
    defer before.deinit();
    const result = try handler(ctx, &args);
    errdefer freeResult(result);
    try testing.expect(result.success);
    try testing.expect(result.message == null);
    try testing.expect(capture.contains("dry run: no changes made"));
    var after = try mere.install.test_support.StateSnapshot.capture(testing.allocator, ctx.root_path);
    defer after.deinit();
    try before.expectUnchanged(&after);

    // The plan comes back as data too, for the profile asked for.
    try testing.expect(ctx.plan_collector == null);
    const change = result.payload.?.change;
    try testing.expect(change.dry_run);
    try testing.expectEqualStrings(profile_name orelse "system", change.profile);
    for (change.plans.plans.items) |plan| try testing.expectEqualStrings(change.profile, plan.profile);
    return change;
}

/// Free a change that a test took out of a command result.
fn freeChange(change: *payload.Change) void {
    var data: payload.Payload = .{ .change = change };
    data.deinit(std.testing.allocator);
}

fn expectOnlyEntry(change: *const payload.Change, name: []const u8, kind: mere.plan.Change) !mere.plan.Entry {
    try std.testing.expectEqual(@as(usize, 1), change.plans.plans.items.len);
    const entries = change.plans.plans.items[0].entries;
    try std.testing.expectEqual(@as(usize, 1), entries.len);
    try std.testing.expectEqualStrings(name, entries[0].name);
    try std.testing.expectEqual(kind, entries[0].change);
    return entries[0];
}

test "install, upgrade, and uninstall --dry-run leave the store, profiles, and GC roots unchanged" {
    const testing = std.testing;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(mere.path.currentIo(), &path_buf);
    var ctx = mere.Context.init(testing.allocator, path_buf[0..root_len]);
    defer ctx.deinit();
    defer mere.install.test_support.releaseRoot(&ctx);
    ctx.home_dir = ctx.root_path;

    var repo = try mere.install.test_support.Repo.init(&ctx);
    defer repo.deinit();
    try repo.addPackage("A", "1.0.0", &.{});
    try repo.addPackage("C", "1.0.0", &.{});
    try repo.publish();

    var capture = CaptureEmitter.init(testing.allocator);
    defer capture.deinit();
    ctx.custom_emitter = &capture.emitter;
    defer ctx.custom_emitter = null;

    // An empty root: nothing may be admitted or published, for a named
    // profile or for the default system profile.
    for ([_]?[]const u8{ "work", null }) |profile| {
        const change = try expectDryRunCommandUnchanged(&ctx, &capture, install_cmd.handleInstall, &.{"A"}, profile);
        defer freeChange(change);
        // Without root, an install to the system profile only admits to
        // the store and defers activation, so no profile changes.
        if (change.plans.activation_deferred) {
            try testing.expect(profile == null);
            try testing.expectEqual(@as(usize, 0), change.plans.plans.items.len);
            continue;
        }
        const entry = try expectOnlyEntry(change, "A", .add);
        try testing.expect(entry.old == null);
        try testing.expectEqualStrings("1.0.0", entry.new.?.version);
        try testing.expect(entry.requested);
    }

    var http_client = try mere.download.HttpTransferClient.init(&ctx, "mere");
    defer mere.download.HttpTransferClient.cleanupFn(&ctx, http_client);
    _ = try mere.install.installPackagesFromConfig(&ctx, &.{ "A", "C" }, http_client.client(), "work", .{});
    try repo.addPackage("A", "2.0.0", &.{});
    try repo.publish();

    // A populated profile with an available upgrade.
    freeChange(try expectDryRunCommandUnchanged(&ctx, &capture, install_cmd.handleInstall, &.{"A"}, "work"));
    {
        const change = try expectDryRunCommandUnchanged(&ctx, &capture, upgrade_cmd.handleUpgrade, &.{"A"}, "work");
        defer freeChange(change);
        try testing.expect(capture.contains("upgrade  A  1.0.0-1 → 2.0.0-1"));
        const entry = try expectOnlyEntry(change, "A", .upgrade);
        try testing.expectEqualStrings("1.0.0", entry.old.?.version);
        try testing.expectEqualStrings("2.0.0", entry.new.?.version);
        try testing.expectEqual(@as(usize, 1), change.plans.plans.items[0].unchanged);
    }
    {
        const change = try expectDryRunCommandUnchanged(&ctx, &capture, uninstall_cmd.handleUninstall, &.{"C"}, "work");
        defer freeChange(change);
        try testing.expect(capture.contains("remove  C  1.0.0-1"));
        const entry = try expectOnlyEntry(change, "C", .remove);
        try testing.expectEqualStrings("1.0.0", entry.old.?.version);
        try testing.expect(entry.new == null);
    }
}

fn freeResult(result: types.CommandResult) void {
    if (result.payload) |data| {
        var owned = data;
        owned.deinit(std.testing.allocator);
    }
    if (result.message) |message| std.testing.allocator.free(message);
    if (result.segments) |segments| {
        for (segments) |segment| std.testing.allocator.free(segment.text);
        std.testing.allocator.free(segments);
    }
}

test "profile lock writes state through a symlink, keeps the file's mode, and changes no store state" {
    const testing = std.testing;
    const io = mere.path.currentIo();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &path_buf);
    var ctx = mere.Context.init(testing.allocator, path_buf[0..root_len]);
    defer ctx.deinit();
    defer mere.install.test_support.releaseRoot(&ctx);
    ctx.home_dir = ctx.root_path;

    var repo = try mere.install.test_support.Repo.init(&ctx);
    defer repo.deinit();
    try repo.addPackage("A", "1.0.0", &.{"B"});
    try repo.addPackage("B", "1.0.0", &.{});
    try repo.publish();

    var capture = CaptureEmitter.init(testing.allocator);
    defer capture.deinit();
    ctx.custom_emitter = &capture.emitter;
    defer ctx.custom_emitter = null;

    // The project lives outside the store root; its profile.kdl is a link
    // to a shared file with a restricted mode.
    var project = testing.tmpDir(.{ .iterate = true });
    defer project.cleanup();
    try project.dir.writeFile(io, .{ .sub_path = "shared.kdl", .data = "// shared tools\nprofile {\n    package \"A\" constraint=\">=1\" // the entry point\n}\n" });
    try project.dir.setFilePermissions(io, "shared.kdl", .fromMode(0o640), .{});
    try project.dir.symLink(io, "shared.kdl", "profile.kdl", .{});
    var project_buf: [std.fs.max_path_bytes]u8 = undefined;
    const project_len = try project.dir.realPath(io, &project_buf);
    const link_path = try std.fs.path.join(testing.allocator, &.{ project_buf[0..project_len], "profile.kdl" });
    defer testing.allocator.free(link_path);

    var before = try mere.install.test_support.StateSnapshot.capture(testing.allocator, ctx.root_path);
    defer before.deinit();
    var args = try makeArgs(&.{link_path});
    defer args.deinit();
    const result = try profile_cmd.handleLock(&ctx, &args);
    defer freeResult(result);
    try testing.expect(result.success);
    var after = try mere.install.test_support.StateSnapshot.capture(testing.allocator, ctx.root_path);
    defer after.deinit();
    try before.expectUnchanged(&after);

    // The link still points at the shared file, which now holds the state.
    var link_buf: [std.fs.max_path_bytes]u8 = undefined;
    const link_len = try project.dir.readLink(io, "profile.kdl", &link_buf);
    try testing.expectEqualStrings("shared.kdl", link_buf[0..link_len]);
    const stat = try project.dir.statFile(io, "shared.kdl", .{});
    try testing.expectEqual(@as(std.posix.mode_t, 0o640), stat.permissions.toMode() & 0o777);
    const content = try project.dir.readFileAlloc(io, "shared.kdl", testing.allocator, .unlimited);
    defer testing.allocator.free(content);
    try testing.expect(std.mem.indexOf(u8, content, "content-hash=") != null);
    try testing.expect(std.mem.indexOf(u8, content, "constraint=\">=1\"") != null);
    try testing.expect(std.mem.indexOf(u8, content, "package \"B\"") != null);
    // The lock changes package entries only: comments stay where they were.
    try testing.expect(std.mem.startsWith(u8, content, "// shared tools\nprofile {\n    package \"A\" version="));
    try testing.expect(std.mem.indexOf(u8, content, " // the entry point\n") != null);

    // No temporary file is left beside it.
    var it = project.dir.iterate();
    var names: usize = 0;
    while (try it.next(io)) |_| names += 1;
    try testing.expectEqual(@as(usize, 2), names);

    // A missing file is an input error that names the file.
    var missing_args = try makeArgs(&.{"/nonexistent/profile.kdl"});
    defer missing_args.deinit();
    const missing = try profile_cmd.handleLock(&ctx, &missing_args);
    defer freeResult(missing);
    try testing.expect(!missing.success);
    try testing.expectEqual(@as(u8, 2), missing.exit_code);
}

test "profile lock leaves a file alone that changed while it was being resolved" {
    const testing = std.testing;
    const io = mere.path.currentIo();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &path_buf);
    var ctx = mere.Context.init(testing.allocator, path_buf[0..root_len]);
    defer ctx.deinit();

    try tmp.dir.writeFile(io, .{ .sub_path = "profile.kdl", .data = "package \"A\"\n// edited\n" });
    const target = try std.fs.path.join(testing.allocator, &.{ ctx.root_path, "profile.kdl" });
    defer testing.allocator.free(target);

    try testing.expectError(error.InvalidInput, profile_cmd.replaceFile(&ctx, target, target, "package \"A\"\n", "locked\n"));
    const content = try tmp.dir.readFileAlloc(io, "profile.kdl", testing.allocator, .unlimited);
    defer testing.allocator.free(content);
    try testing.expectEqualStrings("package \"A\"\n// edited\n", content);
    var it = tmp.dir.iterate();
    var names: usize = 0;
    while (try it.next(io)) |_| names += 1;
    try testing.expectEqual(@as(usize, 1), names);
}

fn expectShellSelects(ctx: *mere.Context, profile_name: []const u8, version: []const u8) !void {
    const selection = (try mere.install.test_support.profileSelection(ctx, profile_name, "A")) orelse return error.TestUnexpectedResult;
    defer ctx.allocator.free(selection.version);
    defer ctx.allocator.free(selection.content_hash);
    try std.testing.expectEqualStrings(version, selection.version);
}

test "mere shell refreshes unlocked files, reuses locked ones, and falls back when it cannot refresh" {
    const testing = std.testing;
    const io = mere.path.currentIo();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &path_buf);
    var ctx = mere.Context.init(testing.allocator, path_buf[0..root_len]);
    defer ctx.deinit();
    defer mere.install.test_support.releaseRoot(&ctx);
    ctx.home_dir = ctx.root_path;

    var repo = try mere.install.test_support.Repo.init(&ctx);
    defer repo.deinit();
    try repo.addPackage("A", "1.0.0", &.{});
    try repo.publish();

    var capture = CaptureEmitter.init(testing.allocator);
    defer capture.deinit();
    ctx.custom_emitter = &capture.emitter;
    defer ctx.custom_emitter = null;

    var project = testing.tmpDir(.{});
    defer project.cleanup();
    var project_buf: [std.fs.max_path_bytes]u8 = undefined;
    const project_len = try project.dir.realPath(io, &project_buf);
    const loose_path = try std.fs.path.join(testing.allocator, &.{ project_buf[0..project_len], "loose.kdl" });
    defer testing.allocator.free(loose_path);
    const locked_path = try std.fs.path.join(testing.allocator, &.{ project_buf[0..project_len], "locked.kdl" });
    defer testing.allocator.free(locked_path);
    try project.dir.writeFile(io, .{ .sub_path = "loose.kdl", .data = "profile {\n    package \"A\"\n}\n" });

    // A loose file is built, then follows the repository on the next entry.
    const loose = try shell_cmd.buildProfileFromFile(&ctx, loose_path);
    defer testing.allocator.free(loose);
    try expectShellSelects(&ctx, loose, "1.0.0");
    const first = (try mere.install.test_support.profileSelection(&ctx, loose, "A")).?;
    defer testing.allocator.free(first.version);
    defer testing.allocator.free(first.content_hash);

    try repo.addPackage("A", "2.0.0", &.{});
    try repo.publish();
    testing.allocator.free(try shell_cmd.buildProfileFromFile(&ctx, loose_path));
    try expectShellSelects(&ctx, loose, "2.0.0");

    // A file locked to the first artifact is built with it.
    const locked_content = try std.fmt.allocPrint(testing.allocator, "profile {{\n    package \"A\" content-hash=\"{s}\"\n}}\n", .{first.content_hash});
    defer testing.allocator.free(locked_content);
    try project.dir.writeFile(io, .{ .sub_path = "locked.kdl", .data = locked_content });
    const locked = try shell_cmd.buildProfileFromFile(&ctx, locked_path);
    defer testing.allocator.free(locked);
    try expectShellSelects(&ctx, locked, "1.0.0");

    // With the repository unreachable, the locked shell is entered without
    // resolving, and the loose one falls back with a warning that names the
    // failure.
    const config = &ctx.configuration.?;
    const reachable = config.repos.items[0].url;
    config.repos.items[0].url = "file:///nonexistent/mere-fixture-repo";
    defer config.repos.items[0].url = reachable;

    capture.clear();
    testing.allocator.free(try shell_cmd.buildProfileFromFile(&ctx, locked_path));
    try testing.expect(!capture.contains("could not refresh"));
    try expectShellSelects(&ctx, locked, "1.0.0");

    testing.allocator.free(try shell_cmd.buildProfileFromFile(&ctx, loose_path));
    try testing.expect(capture.contains("could not refresh the shell for"));
    try testing.expect(capture.contains("using the shell built earlier"));
    try testing.expect(capture.contains("\"fixture\" - repository synchronization failed"));
    try testing.expect(ctx.diagnostic_context == null);
    try expectShellSelects(&ctx, loose, "2.0.0");
}

test "profile apply makes a profile's requested packages exactly the file's" {
    const testing = std.testing;
    const io = mere.path.currentIo();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &path_buf);
    var ctx = mere.Context.init(testing.allocator, path_buf[0..root_len]);
    defer ctx.deinit();
    defer mere.install.test_support.releaseRoot(&ctx);
    ctx.home_dir = ctx.root_path;

    var repo = try mere.install.test_support.Repo.init(&ctx);
    defer repo.deinit();
    try repo.addPackage("A", "1.0.0", &.{});
    try repo.addPackage("B", "1.0.0", &.{});
    try repo.publish();

    var capture = CaptureEmitter.init(testing.allocator);
    defer capture.deinit();
    ctx.custom_emitter = &capture.emitter;
    defer ctx.custom_emitter = null;

    var http_client = try mere.download.HttpTransferClient.init(&ctx, "mere");
    defer mere.download.HttpTransferClient.cleanupFn(&ctx, http_client);
    _ = try mere.install.installPackagesFromConfig(&ctx, &.{ "A", "B" }, http_client.client(), "work", .{});

    var project = testing.tmpDir(.{});
    defer project.cleanup();
    try project.dir.writeFile(io, .{ .sub_path = "profile.kdl", .data = "profile {\n    package \"A\"\n}\n" });
    var project_buf: [std.fs.max_path_bytes]u8 = undefined;
    const project_len = try project.dir.realPath(io, &project_buf);
    const file_path = try std.fs.path.join(testing.allocator, &.{ project_buf[0..project_len], "profile.kdl" });
    defer testing.allocator.free(file_path);

    var args = try makeArgs(&.{file_path});
    defer args.deinit();
    try args.flags.put("profile", .{ .string = "work" });
    capture.clear();
    const result = try profile_cmd.handleApply(&ctx, &args);
    defer freeResult(result);
    try testing.expect(result.success);
    try testing.expect(ctx.plan_collector == null);

    // The applied plan comes back as data: B, no longer asked for, is
    // removed, and the change names the file it applied.
    const change = result.payload.?.change;
    try testing.expect(!change.dry_run);
    try testing.expectEqualStrings(file_path, change.applied_from.?);
    try testing.expectEqualStrings("work", change.profile);
    try testing.expectEqual(@as(usize, 1), change.plans.plans.items.len);
    const entry = try expectOnlyEntry(change, "B", .remove);
    try testing.expect(entry.requested);

    // Rendered for people, the plan is not repeated (it was printed before
    // the work); only the applied line follows.
    const printed = capture.lines.items.len;
    try testing.expect(capture.contains("remove  B  1.0.0-1"));
    payload.renderHuman(&ctx, .profile, &result.payload.?);
    try testing.expectEqual(printed + 1, capture.lines.items.len);
    const applied_line = try std.fmt.allocPrint(testing.allocator, "profile applied: {s} → 'work'", .{file_path});
    defer testing.allocator.free(applied_line);
    try testing.expectEqualStrings(applied_line, capture.lines.items[printed]);

    const a = (try mere.install.test_support.profileSelection(&ctx, "work", "A")) orelse return error.TestUnexpectedResult;
    testing.allocator.free(a.version);
    testing.allocator.free(a.content_hash);
    try testing.expect((try mere.install.test_support.profileSelection(&ctx, "work", "B")) == null);
}

test "profile apply says what is wrong with the file" {
    const testing = std.testing;
    const io = mere.path.currentIo();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &path_buf);
    var ctx = mere.Context.init(testing.allocator, path_buf[0..root_len]);
    defer ctx.deinit();
    ctx.home_dir = ctx.root_path;

    try tmp.dir.createDirPath(io, "directory");
    try tmp.dir.writeFile(io, .{ .sub_path = "broken", .data = "profile {\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "other", .data = "package \"A\"\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "empty", .data = "profile {\n}\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "closed", .data = "profile {\n}\n" });
    try tmp.dir.setFilePermissions(io, "closed", .fromMode(0), .{});

    const cases = [_]struct { name: []const u8, detail: []const u8 }{
        .{ .name = "missing", .detail = "the profile file could not be opened: FileNotFound" },
        .{ .name = "directory", .detail = "the profile file could not be read: IsDir" },
        .{ .name = "broken", .detail = "the profile file is not a valid profile.kdl" },
        .{ .name = "other", .detail = "the profile file is not a valid profile.kdl" },
        .{ .name = "empty", .detail = "the profile file names no packages" },
        .{ .name = "closed", .detail = "the profile file could not be opened: AccessDenied" },
    };
    for (cases) |case| {
        // Root reads the file whatever its mode.
        if (mere.store.isPrivileged() and std.mem.eql(u8, case.name, "closed")) continue;
        const file_path = try std.fs.path.join(testing.allocator, &.{ ctx.root_path, case.name });
        defer testing.allocator.free(file_path);
        var args = try makeArgs(&.{file_path});
        defer args.deinit();
        try args.flags.put("profile", .{ .string = "work" });
        const result = try profile_cmd.handleApply(&ctx, &args);
        defer freeResult(result);
        try testing.expect(!result.success);
        try testing.expectEqual(@as(u8, 2), result.exit_code);
        try testing.expectEqualStrings(file_path, result.failure.?.subject.?);
        try testing.expectEqualStrings(case.detail, result.failure.?.detail.?);
        ctx.resetDiagnostics();
    }
}

test "a lock whose constraint was edited past it is refused by shell and apply and resolved again by lock" {
    const testing = std.testing;
    const io = mere.path.currentIo();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &path_buf);
    var ctx = mere.Context.init(testing.allocator, path_buf[0..root_len]);
    defer ctx.deinit();
    defer mere.install.test_support.releaseRoot(&ctx);
    ctx.home_dir = ctx.root_path;

    var repo = try mere.install.test_support.Repo.init(&ctx);
    defer repo.deinit();
    try repo.addPackage("A", "1.0.0", &.{});
    try repo.publish();

    var capture = CaptureEmitter.init(testing.allocator);
    defer capture.deinit();
    ctx.custom_emitter = &capture.emitter;
    defer ctx.custom_emitter = null;

    var project = testing.tmpDir(.{});
    defer project.cleanup();
    try project.dir.writeFile(io, .{ .sub_path = "profile.kdl", .data = "profile {\n    package \"A\" constraint=\">=1\"\n}\n" });
    var project_buf: [std.fs.max_path_bytes]u8 = undefined;
    const project_len = try project.dir.realPath(io, &project_buf);
    const file_path = try std.fs.path.join(testing.allocator, &.{ project_buf[0..project_len], "profile.kdl" });
    defer testing.allocator.free(file_path);

    var lock_args = try makeArgs(&.{file_path});
    defer lock_args.deinit();
    const locked = try profile_cmd.handleLock(&ctx, &lock_args);
    freeResult(locked);
    try testing.expect(locked.success);

    // The user raises the constraint past the locked 1.0.0.
    try repo.addPackage("A", "2.0.0", &.{});
    try repo.publish();
    const content = try project.dir.readFileAlloc(io, "profile.kdl", testing.allocator, .unlimited);
    defer testing.allocator.free(content);
    const edited = try std.mem.replaceOwned(u8, testing.allocator, content, "constraint=\">=1\"", "constraint=\">=2\"");
    defer testing.allocator.free(edited);
    try project.dir.writeFile(io, .{ .sub_path = "profile.kdl", .data = edited });

    // Even a shell built earlier from this exact file (by a mere without
    // this check) is not reused.
    const edited_hash = try mere.hash.calculateBytesHash(testing.allocator, edited);
    defer testing.allocator.free(edited_hash);
    const earlier_root = try std.fmt.allocPrint(testing.allocator, "{s}/mere/profiles/shell-{s}/root", .{ ctx.root_path, edited_hash[0..12] });
    defer testing.allocator.free(earlier_root);
    try mere.path.ensureDirExists(earlier_root);
    try testing.expectError(error.InvalidInput, shell_cmd.buildProfileFromFile(&ctx, file_path));
    ctx.resetDiagnostics();

    var apply_args = try makeArgs(&.{file_path});
    defer apply_args.deinit();
    try apply_args.flags.put("profile", .{ .string = "work" });
    const applied = try profile_cmd.handleApply(&ctx, &apply_args);
    defer freeResult(applied);
    try testing.expect(!applied.success);
    try testing.expect(applied.payload == null);
    try testing.expect(ctx.plan_collector == null);
    try testing.expectEqual(@as(u8, 2), applied.exit_code);
    // The error names the entry and how to fix it.
    const message = applied.message orelse return error.TestUnexpectedResult;
    try testing.expect(std.mem.indexOf(u8, message, "A") != null);
    try testing.expect(std.mem.indexOf(u8, message, "locks version 1.0.0, which its constraint \">=2\" does not allow; run `mere profile lock`") != null);

    // Lock resolves the entry again from its constraint and says so.
    capture.clear();
    const relocked = try profile_cmd.handleLock(&ctx, &lock_args);
    freeResult(relocked);
    try testing.expect(relocked.success);
    try testing.expect(capture.contains("does not allow the recorded version"));
    const after = try project.dir.readFileAlloc(io, "profile.kdl", testing.allocator, .unlimited);
    defer testing.allocator.free(after);
    try testing.expect(std.mem.indexOf(u8, after, "version=\"2.0.0\"") != null);
    try testing.expect(std.mem.indexOf(u8, after, "constraint=\">=2\"") != null);

    const shell = try shell_cmd.buildProfileFromFile(&ctx, file_path);
    defer testing.allocator.free(shell);
    try expectShellSelects(&ctx, shell, "2.0.0");
}

test "profile lock rewrites a file it cannot follow in canonical form and warns" {
    const testing = std.testing;
    const io = mere.path.currentIo();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &path_buf);
    var ctx = mere.Context.init(testing.allocator, path_buf[0..root_len]);
    defer ctx.deinit();
    defer mere.install.test_support.releaseRoot(&ctx);
    ctx.home_dir = ctx.root_path;

    var repo = try mere.install.test_support.Repo.init(&ctx);
    defer repo.deinit();
    try repo.addPackage("A", "1.0.0", &.{});
    try repo.publish();

    var capture = CaptureEmitter.init(testing.allocator);
    defer capture.deinit();
    ctx.custom_emitter = &capture.emitter;
    defer ctx.custom_emitter = null;

    // The parser reads a quoted node name; the layout scanner does not.
    var project = testing.tmpDir(.{});
    defer project.cleanup();
    try project.dir.writeFile(io, .{ .sub_path = "profile.kdl", .data = "// tools\nprofile {\n    \"package\" \"A\"\n}\n" });
    var project_buf: [std.fs.max_path_bytes]u8 = undefined;
    const project_len = try project.dir.realPath(io, &project_buf);
    const file_path = try std.fs.path.join(testing.allocator, &.{ project_buf[0..project_len], "profile.kdl" });
    defer testing.allocator.free(file_path);

    var args = try makeArgs(&.{file_path});
    defer args.deinit();
    const result = try profile_cmd.handleLock(&ctx, &args);
    defer freeResult(result);
    try testing.expect(result.success);
    try testing.expect(capture.contains("could not keep the layout of"));
    const content = try project.dir.readFileAlloc(io, "profile.kdl", testing.allocator, .unlimited);
    defer testing.allocator.free(content);
    try testing.expect(std.mem.startsWith(u8, content, "profile {\n    schema-version "));
    try testing.expect(std.mem.indexOf(u8, content, "package \"A\" version=\"1.0.0\"") != null);
}

test "profile list returns every profile, sorted, as a payload and renders it" {
    const testing = std.testing;
    const io = mere.path.currentIo();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &path_buf);
    var ctx = mere.Context.init(testing.allocator, path_buf[0..root_len]);
    defer ctx.deinit();

    var args = types.ParsedArgs.init(testing.allocator);
    defer args.deinit();

    // No profiles directory at all.
    {
        var result = try profile_cmd.handleList(&ctx, &args);
        try testing.expect(result.payload.?.profiles == null);
        result.payload.?.deinit(testing.allocator);
    }

    // Created out of order: "work" in the single-root layout, "scratch"
    // empty, "dev" generational with a change from an older release
    // awaiting adoption beside `current`, "lost" broken (generations but
    // no `current`), and the system profile with no generations yet.
    try tmp.dir.createDirPath(io, "mere/profiles/work/root");
    try tmp.dir.createDirPath(io, "mere/profiles/scratch");
    try tmp.dir.createDirPath(io, "mere/profiles/dev/gen-1");
    try tmp.dir.createDirPath(io, "mere/profiles/dev/gen-2");
    try tmp.dir.createDirPath(io, "mere/profiles/dev/root");
    try tmp.dir.symLink(io, "gen-2", "mere/profiles/dev/current", .{});
    try tmp.dir.createDirPath(io, "mere/profiles/lost/gen-1");
    try tmp.dir.createDirPath(io, "mere/profiles/lost/gen-2");
    try tmp.dir.createDirPath(io, "mere/profiles/system");
    try tmp.dir.createDirPath(io, "mere/store");

    var capture = CaptureEmitter.init(testing.allocator);
    defer capture.deinit();
    ctx.setEmitter(&capture.emitter);

    const result = try profile_cmd.handleList(&ctx, &args);
    try testing.expect(result.message == null);
    var data = result.payload.?;
    defer data.deinit(testing.allocator);
    // A broken profile is listed, not a failure of the whole listing.
    const profiles = data.profiles.?;
    try testing.expectEqual(@as(usize, 5), profiles.len);
    try testing.expectEqualStrings("dev", profiles[0].name);
    const dev = profiles[0].state.published;
    try testing.expectEqual(@as(?u32, 2), dev.current);
    try testing.expectEqual(@as(usize, 2), dev.generations);
    try testing.expect(dev.awaiting_adoption);
    try testing.expectEqualStrings("lost", profiles[1].name);
    try testing.expectEqualStrings("it has generations but no 'current'", profiles[1].state.broken.reason);
    try testing.expectEqual(@as(usize, 2), profiles[1].state.broken.generations);
    try testing.expectEqualStrings("scratch", profiles[2].name);
    try testing.expect(profiles[2].state == .empty);
    try testing.expectEqualStrings("system", profiles[3].name);
    try testing.expect(profiles[3].state.system.current == null);
    try testing.expectEqual(@as(usize, 0), profiles[3].state.system.generations);
    try testing.expectEqualStrings("work", profiles[4].name);
    const work = profiles[4].state.published;
    try testing.expect(work.current == null);
    try testing.expect(!work.awaiting_adoption);

    // The adoption is warned about once, for "dev" only.
    try testing.expectEqual(@as(usize, 0), capture.result_lines);
    try testing.expectEqual(@as(usize, 1), capture.lines.items.len);
    try testing.expect(capture.contains("profile 'dev' holds a change from an older release"));

    capture.clear();
    payload.renderHuman(&ctx, .profile, &data);
    try testing.expectEqual(@as(usize, 6), capture.result_lines);
    try testing.expectEqualStrings("Profiles:", capture.lines.items[0]);
    try testing.expectEqualStrings("dev: gen-2 (2 generations)", capture.lines.items[1]);
    try testing.expectEqualStrings("lost: broken, it has generations but no 'current' (2 generations)", capture.lines.items[2]);
    try testing.expectEqualStrings("scratch: (empty)", capture.lines.items[3]);
    try testing.expectEqualStrings("system [system]: (no current generation, 0 generations)", capture.lines.items[4]);
    try testing.expectEqualStrings("work: root (single-root layout, 0 generations)", capture.lines.items[5]);

    var view = try viewOf(&data);
    defer view.deinit();
    const listed = view.value.object.get("profiles").?.array.items;
    try testing.expectEqual(@as(usize, 5), listed.len);
    const dev_view = listed[0].object;
    try testing.expectEqualStrings("published", dev_view.get("state").?.string);
    try testing.expectEqual(@as(i64, 2), dev_view.get("current_generation").?.integer);
    try testing.expectEqual(@as(i64, 2), dev_view.get("generations").?.integer);
    try testing.expect(dev_view.get("awaiting_adoption").?.bool);
    try testing.expect(dev_view.get("problem").? == .null);
    const lost_view = listed[1].object;
    try testing.expectEqualStrings("broken", lost_view.get("state").?.string);
    try testing.expect(lost_view.get("current_generation").? == .null);
    try testing.expectEqualStrings("it has generations but no 'current'", lost_view.get("problem").?.string);
    const scratch = listed[2].object;
    try testing.expectEqualStrings("named", scratch.get("kind").?.string);
    try testing.expectEqualStrings("empty", scratch.get("state").?.string);
    try testing.expectEqual(@as(i64, 0), scratch.get("generations").?.integer);
    const system = listed[3].object;
    try testing.expectEqualStrings("system", system.get("kind").?.string);
    try testing.expect(system.get("state").? == .null);
    try testing.expect(system.get("current_generation").? == .null);
    try testing.expectEqual(@as(i64, 0), system.get("generations").?.integer);
    try testing.expect(!system.get("awaiting_adoption").?.bool);
    const work_view = listed[4].object;
    try testing.expectEqualStrings("published", work_view.get("state").?.string);
    try testing.expect(work_view.get("current_generation").? == .null);
}

test "the shell warns about a change awaiting adoption, not about the single-root layout" {
    const testing = std.testing;
    const io = mere.path.currentIo();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &path_buf);
    var ctx = mere.Context.init(testing.allocator, path_buf[0..root_len]);
    defer ctx.deinit();
    var capture = CaptureEmitter.init(testing.allocator);
    defer capture.deinit();
    ctx.setEmitter(&capture.emitter);

    try tmp.dir.createDirPath(io, "mere/store");
    try tmp.dir.createDirPath(io, "mere/profiles/dev/gen-1");
    try tmp.dir.createDirPath(io, "mere/profiles/dev/root");
    try tmp.dir.symLink(io, "gen-1", "mere/profiles/dev/current", .{});
    try tmp.dir.createDirPath(io, "mere/profiles/old/root");

    // The shell enters `current`, and says the root/ beside it is not in it.
    const dev = try shell_cmd.resolveProfileRoot(&ctx, "dev");
    defer testing.allocator.free(dev);
    try testing.expect(std.mem.endsWith(u8, dev, "/mere/profiles/dev/gen-1"));
    try testing.expectEqual(@as(usize, 1), capture.lines.items.len);
    try testing.expect(capture.contains("profile 'dev' holds a change from an older release"));

    capture.clear();
    const old = try shell_cmd.resolveProfileRoot(&ctx, "old");
    defer testing.allocator.free(old);
    try testing.expect(std.mem.endsWith(u8, old, "/mere/profiles/old/root"));
    try testing.expectEqual(@as(usize, 0), capture.lines.items.len);
}

test "profile list reports a named profile it cannot read" {
    const testing = std.testing;
    if (std.os.linux.geteuid() == 0) return error.SkipZigTest;
    const io = mere.path.currentIo();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &path_buf);
    var ctx = mere.Context.init(testing.allocator, path_buf[0..root_len]);
    defer ctx.deinit();

    var args = types.ParsedArgs.init(testing.allocator);
    defer args.deinit();

    try tmp.dir.createDirPath(io, "mere/profiles/private/gen-1");
    try tmp.dir.createDirPath(io, "mere/profiles/open/gen-1");
    try tmp.dir.createDirPath(io, "mere/store");
    // Another user's private profile: no access at all.
    var private_dir = try tmp.dir.openDir(io, "mere/profiles/private", .{});
    defer private_dir.close(io);
    try private_dir.setPermissions(io, .fromMode(0o000));
    defer private_dir.setPermissions(io, .fromMode(0o755)) catch {};

    const result = try profile_cmd.handleList(&ctx, &args);
    try testing.expect(result.message == null);
    var data = result.payload.?;
    defer data.deinit(testing.allocator);
    const profiles = data.profiles.?;
    try testing.expectEqual(@as(usize, 2), profiles.len);
    try testing.expectEqualStrings("open", profiles[0].name);
    try testing.expectEqual(@as(?u32, 1), profiles[0].state.published.current);
    try testing.expectEqualStrings("private", profiles[1].name);
    try testing.expectEqualStrings("permission denied", profiles[1].state.unreadable);
    // It is told in the list, and is no failure of the command.
    try testing.expect(ctx.diagnostic_context == null);

    // A command about that one profile fails, saying why.
    try args.flags.put("profile", .{ .string = "private" });
    for ([_]*const fn (*mere.Context, *const types.ParsedArgs) mere.errors.MereError!types.CommandResult{ history_cmd.handleHistory, rollback_cmd.handleRollback, generation_cmd.handleList }) |handle| {
        ctx.resetDiagnostics();
        const refused = try handle(&ctx, &args);
        defer freeResult(refused);
        try testing.expect(!refused.success);
        try mere.errors.expectExplained(&ctx, error.PermissionDenied, .{ .subject = "/profiles/private", .details = "failed to open the profile (AccessDenied)" });
    }

    var view = try viewOf(&data);
    defer view.deinit();
    const private = view.value.object.get("profiles").?.array.items[1].object;
    try testing.expectEqualStrings("unreadable", private.get("state").?.string);
    try testing.expect(private.get("generations").? == .null);
    try testing.expectEqualStrings("permission denied", private.get("problem").?.string);
}

test "store verify returns its report as a payload, with a failure when it finds issues" {
    const testing = std.testing;
    const io = mere.path.currentIo();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &path_buf);
    var ctx = mere.Context.init(testing.allocator, path_buf[0..root_len]);
    defer ctx.deinit();
    var capture = CaptureEmitter.init(testing.allocator);
    defer capture.deinit();
    ctx.setEmitter(&capture.emitter);

    try tmp.dir.createDirPath(io, "mere/store");
    try tmp.dir.createDirPath(io, "mere/profiles/system");
    try tmp.dir.createDirPath(io, "mere/gc-roots");

    // The store check needs trusted keys, which a test root has none of.
    var args = types.ParsedArgs.init(testing.allocator);
    defer args.deinit();
    try args.flags.put("profiles", .{ .bool = true });
    try args.flags.put("gc-roots", .{ .bool = true });

    {
        const result = try verify_cmd.handleVerify(&ctx, &args);
        try testing.expect(result.success);
        try testing.expect(result.failure == null);
        var data = result.payload.?;
        defer data.deinit(testing.allocator);
        const verification = &data.verification;
        try testing.expect(!verification.store and verification.profiles and verification.gc_roots);
        try testing.expectEqual(@as(usize, 0), verification.report.issues.items.len);
    }

    // A regular file among the GC roots is an issue.
    try tmp.dir.writeFile(io, .{ .sub_path = "mere/gc-roots/stray", .data = "" });
    const result = try verify_cmd.handleVerify(&ctx, &args);
    var data = result.payload.?;
    defer data.deinit(testing.allocator);
    try testing.expect(!result.success);
    try testing.expectEqual(@as(u8, 1), result.exit_code);
    try testing.expectEqual(mere.errors.Code.failed, result.failure.?.code);
    const report = &data.verification.report;
    try testing.expectEqual(@as(usize, 1), report.issues.items.len);
    try testing.expectEqual(mere.verify.IssueKind.gc_roots, report.issues.items[0].kind);
    try testing.expectEqual(@as(usize, 1), report.gc_roots_issues);

    capture.clear();
    payload.renderHuman(&ctx, .verify, &data);
    try testing.expectEqual(@as(usize, 5), capture.result_lines);
    try testing.expectEqualStrings("verify summary:", capture.lines.items[0]);
    try testing.expectEqualStrings("  profiles: checked 0 realizations, issues 0", capture.lines.items[1]);
    try testing.expect(std.mem.startsWith(u8, capture.lines.items[2], "  gc-roots: checked "));
    try testing.expect(std.mem.endsWith(u8, capture.lines.items[2], ", issues 1"));
    try testing.expectEqualStrings("issues:", capture.lines.items[3]);
    try testing.expect(std.mem.startsWith(u8, capture.lines.items[4], "  [gc-roots] "));

    var view = try viewOf(&data);
    defer view.deinit();
    const object = view.value.object;
    try testing.expect(object.get("store").? == .null);
    try testing.expectEqual(@as(i64, 0), object.get("profiles").?.object.get("issues").?.integer);
    try testing.expectEqual(@as(i64, 1), object.get("gc_roots").?.object.get("issues").?.integer);
    const issues = object.get("issues").?.array.items;
    try testing.expectEqual(@as(usize, 1), issues.len);
    try testing.expectEqualStrings("gc_roots", issues[0].object.get("kind").?.string);
    try testing.expect(std.mem.endsWith(u8, issues[0].object.get("path").?.string, "stray"));
}

test "store verify lists runtime findings after the issues, apart from them" {
    const testing = std.testing;
    var ctx = mere.Context.init(testing.allocator, "/test");
    defer ctx.deinit();
    var report: mere.verify.VerifyResult = .{ .runtime = .init(testing.allocator) };
    const runtime = &report.runtime.?;
    runtime.checked = 3;
    try runtime.add(.{ .kind = .missing_symbol, .entry = "/g/usr/bin/dbus-daemon", .object = "/s/dbus-daemon", .symbol = "_dbus_reply" });
    try runtime.add(.{ .kind = .version_not_found, .entry = "/g/usr/bin/a", .object = "/s/a", .symbol = "f", .version = "V2" });
    try runtime.add(.{ .kind = .incomplete, .entry = "/g/usr/bin/b", .object = "/s/b", .library = "libleaf.so.1" });
    try runtime.add(.{ .kind = .incomplete, .entry = "/g/usr/bin/c", .reason = "UnsupportedElf" });
    var data: payload.Payload = .{ .verification = .{ .report = report, .store = false, .profiles = true, .gc_roots = false } };
    defer data.deinit(testing.allocator);

    var capture = CaptureEmitter.init(testing.allocator);
    defer capture.deinit();
    ctx.setEmitter(&capture.emitter);
    payload.renderHuman(&ctx, .verify, &data);
    const expected = [_][]const u8{
        "verify summary:",
        "  profiles: checked 0 realizations, issues 0",
        "  runtime: checked 3 dynamic executables, findings 4 (advisory)",
        "no issues found.",
        "runtime findings (advisory):",
        "  /g/usr/bin/dbus-daemon: /s/dbus-daemon needs _dbus_reply, which nothing it loads at startup exports",
        "  /g/usr/bin/a: /s/a needs f at version V2, which is exported only at other versions",
        "  /g/usr/bin/b: not checked: /s/b needs libleaf.so.1, which no search path holds",
        "  /g/usr/bin/c: not checked (UnsupportedElf)",
    };
    try testing.expectEqual(expected.len, capture.result_lines);
    for (expected, capture.lines.items[0..expected.len]) |want, got| try testing.expectEqualStrings(want, got);

    var view = try viewOf(&data);
    defer view.deinit();
    const findings = view.value.object.get("runtime").?.object.get("diagnostics").?.array.items;
    try testing.expectEqual(@as(usize, 4), findings.len);
    try testing.expectEqualStrings("missing_symbol", findings[0].object.get("kind").?.string);
    try testing.expectEqualStrings("_dbus_reply", findings[0].object.get("symbol").?.string);
    try testing.expect(findings[0].object.get("library").? == .null);
    try testing.expectEqualStrings("version_not_found", findings[1].object.get("kind").?.string);
    try testing.expectEqualStrings("libleaf.so.1", findings[2].object.get("library").?.string);
    try testing.expect(findings[3].object.get("object").? == .null);
}

test "--json store verify writes its report, beside the failure when it finds issues" {
    const testing = std.testing;
    const io = mere.path.currentIo();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = path_buf[0..try tmp.dir.realPath(io, &path_buf)];
    try tmp.dir.createDirPath(io, "mere/profiles/system");
    try tmp.dir.createDirPath(io, "mere/gc-roots");

    const verify = try verify_cmd.createCommand(testing.allocator);
    defer {
        verify.deinit();
        testing.allocator.destroy(verify);
    }
    {
        const runtime_args = [_][]const u8{ "mere", "--json", "verify", "--runtime" };
        var run = try runJsonAt(root, &runtime_args, verify.meta, verify.handler);
        defer run.deinit();
        try testing.expectEqual(@as(u8, 0), run.exit);
        const result = run.get("result").object;
        try testing.expect(result.get("profiles").? == .object);
        try testing.expect(result.get("store").? == .null);
        try testing.expect(result.get("gc_roots").? == .null);
        const runtime = result.get("runtime").?.object;
        try testing.expectEqual(@as(i64, 0), runtime.get("checked").?.integer);
        try testing.expectEqual(@as(usize, 0), runtime.get("diagnostics").?.array.items.len);
    }
    // The store check needs trusted keys, which a test root has none of.
    const argv = [_][]const u8{ "mere", "--json", "verify", "--profiles", "--gc-roots" };
    {
        var run = try runJsonAt(root, &argv, verify.meta, verify.handler);
        defer run.deinit();
        try testing.expectEqual(@as(u8, 0), run.exit);
        const result = run.get("result").object;
        try testing.expect(result.get("store").? == .null);
        try testing.expectEqual(@as(usize, 0), result.get("issues").?.array.items.len);
    }

    try tmp.dir.writeFile(io, .{ .sub_path = "mere/gc-roots/stray", .data = "" });
    var run = try runJsonAt(root, &argv, verify.meta, verify.handler);
    defer run.deinit();
    try testing.expectEqual(@as(u8, 1), run.exit);
    try testing.expectEqualStrings("failed", run.err("code").string);
    try testing.expectEqualStrings("verification found issues", run.err("message").string);
    const result = run.get("result").object;
    try testing.expectEqual(@as(i64, 1), result.get("gc_roots").?.object.get("issues").?.integer);
    try testing.expectEqual(@as(usize, 1), result.get("issues").?.array.items.len);
    try testing.expect(run.error_line);
}

/// Make `root` hold an active system generation whose one package, `myapp`,
/// provides three /etc defaults: one changed in /etc, one missing from it and
/// one unchanged.
fn writeEtcDrift(ctx: *mere.Context, dir: std.Io.Dir) !void {
    const io = mere.path.currentIo();
    const store_name = repeat("a", 64) ++ "-myapp-1.0";
    try dir.createDirPath(io, "mere/store/" ++ store_name ++ "/etc-defaults/myapp");
    inline for (.{ "changed.conf", "missing.conf", "same.conf" }) |name| {
        try dir.writeFile(io, .{ .sub_path = "mere/store/" ++ store_name ++ "/etc-defaults/myapp/" ++ name, .data = "default" });
    }
    try dir.createDirPath(io, "etc/myapp");
    try dir.writeFile(io, .{ .sub_path = "etc/myapp/changed.conf", .data = "edited" });
    try dir.writeFile(io, .{ .sub_path = "etc/myapp/same.conf", .data = "default" });

    const gen_path = try std.fs.path.join(ctx.allocator, &.{ ctx.root_path, "mere", "profiles", "system", "gen-1" });
    defer ctx.allocator.free(gen_path);
    var gen_dir = try mere.path.makePathAndOpenDir(gen_path);
    gen_dir.close(io);
    const store_path = try std.fs.path.join(ctx.allocator, &.{ ctx.root_path, "mere", "store", store_name });
    defer ctx.allocator.free(store_path);
    var manifest = mere.generation.GenerationManifest.init(ctx.allocator, 1);
    defer manifest.deinit();
    try manifest.addPackage("myapp", "1.0", 1, "x86_64", store_path, repeat("a", 64));
    try mere.generation.writeManifest(ctx, gen_path, &manifest);
    try dir.symLink(io, "gen-1", "mere/profiles/system/" ++ mere.generation.CURRENT_SYMLINK, .{});
}

test "etc status returns each default's state as a payload and renders the drift" {
    const testing = std.testing;
    const io = mere.path.currentIo();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = path_buf[0..try tmp.dir.realPath(io, &path_buf)];
    var ctx = mere.Context.init(testing.allocator, root);
    defer ctx.deinit();
    var args = types.ParsedArgs.init(testing.allocator);
    defer args.deinit();

    try writeEtcDrift(&ctx, tmp.dir);
    const changed = try std.fs.path.join(testing.allocator, &.{ root, "etc", "myapp", "changed.conf" });
    defer testing.allocator.free(changed);
    const missing = try std.fs.path.join(testing.allocator, &.{ root, "etc", "myapp", "missing.conf" });
    defer testing.allocator.free(missing);

    {
        const result = try etc_cmd.handleStatus(&ctx, &args);
        try testing.expect(result.message == null);
        var data = result.payload.?;
        defer data.deinit(testing.allocator);
        const status = &data.etc_status;
        try testing.expectEqual(@as(usize, 1), status.differing);
        try testing.expectEqual(@as(usize, 1), status.missing);
        try testing.expectEqual(@as(usize, 1), status.identical);

        var capture = CaptureEmitter.init(testing.allocator);
        defer capture.deinit();
        ctx.setEmitter(&capture.emitter);
        payload.renderHuman(&ctx, .etc, &data);
        const differing_line = try std.fmt.allocPrint(testing.allocator, "  differing: {s} <- myapp", .{changed});
        defer testing.allocator.free(differing_line);
        const missing_line = try std.fmt.allocPrint(testing.allocator, "  missing: {s} <- myapp", .{missing});
        defer testing.allocator.free(missing_line);
        const expected = [_][]const u8{
            "Active system /etc status: 1 differing, 1 missing, 1 unchanged",
            differing_line,
            missing_line,
            "Use 'mere etc diff <path>' to inspect the active default",
            "Use 'mere etc apply <path>' to install or replace with the active default",
        };
        try testing.expectEqual(expected.len, capture.result_lines);
        for (expected, capture.lines.items[0..expected.len]) |want, got| try testing.expectEqualStrings(want, got);

        var view = try viewOf(&data);
        defer view.deinit();
        const object = view.value.object;
        try testing.expectEqual(@as(i64, 1), object.get("differing").?.integer);
        try testing.expectEqual(@as(i64, 1), object.get("missing").?.integer);
        try testing.expectEqual(@as(i64, 1), object.get("unchanged").?.integer);
        const drift = object.get("drift").?.array.items;
        try testing.expectEqual(@as(usize, 2), drift.len);
        try testing.expectEqualStrings(changed, drift[0].object.get("path").?.string);
        try testing.expectEqualStrings("differing", drift[0].object.get("state").?.string);
        try testing.expectEqualStrings("myapp", drift[0].object.get("package").?.string);
        try testing.expectEqualStrings(missing, drift[1].object.get("path").?.string);
        try testing.expectEqualStrings("missing", drift[1].object.get("state").?.string);
    }

    // With /etc back in line with the defaults there is no drift to list.
    try tmp.dir.writeFile(io, .{ .sub_path = "etc/myapp/changed.conf", .data = "default" });
    try tmp.dir.writeFile(io, .{ .sub_path = "etc/myapp/missing.conf", .data = "default" });
    const result = try etc_cmd.handleStatus(&ctx, &args);
    var data = result.payload.?;
    defer data.deinit(testing.allocator);
    var capture = CaptureEmitter.init(testing.allocator);
    defer capture.deinit();
    ctx.setEmitter(&capture.emitter);
    payload.renderHuman(&ctx, .etc, &data);
    try testing.expectEqual(@as(usize, 1), capture.result_lines);
    try testing.expectEqualStrings("No /etc drift relative to the active system generation", capture.lines.items[0]);
    var view = try viewOf(&data);
    defer view.deinit();
    try testing.expectEqual(@as(i64, 3), view.value.object.get("unchanged").?.integer);
    try testing.expectEqual(@as(usize, 0), view.value.object.get("drift").?.array.items.len);
}

test "etc status fails without an active system generation" {
    const testing = std.testing;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = path_buf[0..try tmp.dir.realPath(mere.path.currentIo(), &path_buf)];
    var ctx = mere.Context.init(testing.allocator, root);
    defer ctx.deinit();
    var args = types.ParsedArgs.init(testing.allocator);
    defer args.deinit();

    const result = try etc_cmd.handleStatus(&ctx, &args);
    defer freeResult(result);
    try testing.expect(!result.success);
    try testing.expect(result.payload == null);
    try testing.expectEqualStrings("system profile has no active generation", result.failure.?.summary);
}

test "--json etc status writes the drift as its result" {
    const testing = std.testing;
    const io = mere.path.currentIo();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = path_buf[0..try tmp.dir.realPath(io, &path_buf)];

    const etc_command = try etc_cmd.createCommand(testing.allocator);
    defer {
        var names = [_][]const u8{ "status", "diff", "apply" };
        for (&names) |name| {
            const sub: *command.Command = @constCast(etc_command.findSubcommand(name).?);
            sub.deinit();
            testing.allocator.destroy(sub);
        }
        etc_command.deinit();
        testing.allocator.destroy(etc_command);
    }
    const status = etc_command.findSubcommand("status").?;
    const argv = [_][]const u8{ "mere", "--json", "status" };
    var ctx = mere.Context.init(testing.allocator, root);
    defer ctx.deinit();
    try writeEtcDrift(&ctx, tmp.dir);
    var run = try runJsonAt(root, &argv, status.meta, status.handler);
    defer run.deinit();
    try testing.expectEqual(@as(u8, 0), run.exit);
    try testing.expectEqualStrings("status", run.get("command").string);
    const result = run.get("result").object;
    try testing.expectEqual(@as(i64, 1), result.get("differing").?.integer);
    try testing.expectEqual(@as(i64, 1), result.get("missing").?.integer);
    try testing.expectEqual(@as(i64, 1), result.get("unchanged").?.integer);
    const drift = result.get("drift").?.array.items;
    try testing.expectEqual(@as(usize, 2), drift.len);
    for (drift, [_][]const u8{ "changed.conf", "missing.conf" }, [_][]const u8{ "differing", "missing" }) |entry, file, state| {
        const path = try std.fs.path.join(testing.allocator, &.{ root, "etc", "myapp", file });
        defer testing.allocator.free(path);
        try testing.expectEqualStrings(path, entry.object.get("path").?.string);
        try testing.expectEqualStrings(state, entry.object.get("state").?.string);
        try testing.expectEqualStrings("myapp", entry.object.get("package").?.string);
    }
}

/// `mere etc diff <path>` on the handler, with what it renders for people.
const EtcDiffRun = struct {
    data: payload.Payload,
    capture: CaptureEmitter,
    view: std.json.Parsed(std.json.Value),

    fn init(ctx: *mere.Context, path_arg: []const u8) !EtcDiffRun {
        return initWith(ctx, path_arg, false);
    }

    fn initWith(ctx: *mere.Context, path_arg: []const u8, json: bool) !EtcDiffRun {
        var args = try makeArgs(&.{path_arg});
        defer args.deinit();
        if (json) try args.global_flags.put("json", .{ .bool = true });
        const result = try etc_cmd.handleDiff(ctx, &args);
        try std.testing.expect(result.success and result.message == null);
        var run: EtcDiffRun = .{ .data = result.payload.?, .capture = CaptureEmitter.init(std.testing.allocator), .view = undefined };
        errdefer run.data.deinit(std.testing.allocator);
        errdefer run.capture.deinit();
        ctx.setEmitter(&run.capture.emitter);
        payload.renderHuman(ctx, .etc, &run.data);
        run.view = try viewOf(&run.data);
        return run;
    }

    fn deinit(self: *EtcDiffRun) void {
        self.view.deinit();
        self.capture.deinit();
        self.data.deinit(std.testing.allocator);
    }

    fn field(self: *const EtcDiffRun, key: []const u8) std.json.Value {
        return self.view.value.object.get(key).?;
    }
};

test "etc diff returns the comparison as a payload, with the diff as a raw result" {
    const testing = std.testing;
    const io = mere.path.currentIo();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = path_buf[0..try tmp.dir.realPath(io, &path_buf)];
    var ctx = mere.Context.init(testing.allocator, root);
    defer ctx.deinit();
    try writeEtcDrift(&ctx, tmp.dir);
    const defaults = "mere/store/" ++ repeat("a", 64) ++ "-myapp-1.0/etc-defaults/myapp/";
    // A default that is a symlink, where /etc has a regular file, and one
    // where /etc has the same symlink.
    try tmp.dir.symLink(io, "changed.conf", defaults ++ "link.conf", .{});
    try tmp.dir.writeFile(io, .{ .sub_path = "etc/myapp/link.conf", .data = "default" });
    try tmp.dir.symLink(io, "same.conf", defaults ++ "same-link.conf", .{});
    try tmp.dir.symLink(io, "same.conf", "etc/myapp/same-link.conf", .{});
    const store_defaults = try std.fs.path.join(testing.allocator, &.{ root, defaults });
    defer testing.allocator.free(store_defaults);

    {
        var run = try EtcDiffRun.init(&ctx, "/etc/myapp/changed.conf");
        defer run.deinit();
        const diff = payload.rawHuman(&run.data).?;
        try testing.expect(std.mem.indexOf(u8, diff, "\n-edited") != null);
        try testing.expect(std.mem.indexOf(u8, diff, "\n+default") != null);
        // The diff is the whole human result.
        try testing.expectEqual(@as(usize, 0), run.capture.result_lines);
        const live_path = run.field("path").string;
        try testing.expect(std.mem.endsWith(u8, live_path, "/etc/myapp/changed.conf"));
        try testing.expectEqualStrings("myapp", run.field("package").string);
        try testing.expectEqualStrings("differing", run.field("state").string);
        const live = run.field("live").object;
        try testing.expectEqualStrings(live_path, live.get("path").?.string);
        try testing.expectEqualStrings("file", live.get("kind").?.string);
        const default = run.field("default").object;
        try testing.expect(std.mem.startsWith(u8, default.get("path").?.string, store_defaults));
        try testing.expect(std.mem.endsWith(u8, default.get("path").?.string, "/changed.conf"));
        try testing.expectEqualStrings("file", default.get("kind").?.string);
        try testing.expect(default.get("target").? == .null);
        // The content stays out of the JSON: a script compares the paths.
        try testing.expect(run.view.value.object.get("diff") == null);
    }
    {
        // Under --json the handler does not run diff -u at all.
        var run = try EtcDiffRun.initWith(&ctx, "/etc/myapp/changed.conf", true);
        defer run.deinit();
        try testing.expect(payload.rawHuman(&run.data) == null);
        try testing.expectEqualStrings("differing", run.field("state").string);
    }
    {
        var run = try EtcDiffRun.init(&ctx, "myapp/missing.conf");
        defer run.deinit();
        try testing.expect(std.mem.indexOf(u8, payload.rawHuman(&run.data).?, "\n+default") != null);
        try testing.expectEqualStrings("missing", run.field("state").string);
        try testing.expect(run.field("live") == .null);
    }
    {
        var run = try EtcDiffRun.init(&ctx, "etc/myapp/same.conf");
        defer run.deinit();
        try testing.expect(payload.rawHuman(&run.data) == null);
        try testing.expectEqual(@as(usize, 1), run.capture.result_lines);
        try testing.expectEqualStrings("Files are identical", run.capture.lines.items[0]);
        try testing.expectEqualStrings("unchanged", run.field("state").string);
    }
    {
        var run = try EtcDiffRun.init(&ctx, "myapp/link.conf");
        defer run.deinit();
        try testing.expect(payload.rawHuman(&run.data) == null);
        try testing.expectEqual(@as(usize, 2), run.capture.result_lines);
        try testing.expectEqualStrings("Current /etc entry: file", run.capture.lines.items[0]);
        try testing.expectEqualStrings("Active default: symlink -> changed.conf", run.capture.lines.items[1]);
        try testing.expectEqualStrings("differing", run.field("state").string);
        const default = run.field("default").object;
        try testing.expectEqualStrings("symlink", default.get("kind").?.string);
        try testing.expectEqualStrings("changed.conf", default.get("target").?.string);
    }
    {
        var run = try EtcDiffRun.init(&ctx, "myapp/same-link.conf");
        defer run.deinit();
        try testing.expect(payload.rawHuman(&run.data) == null);
        try testing.expectEqual(@as(usize, 1), run.capture.result_lines);
        try testing.expectEqualStrings("Symlinks are identical", run.capture.lines.items[0]);
        try testing.expectEqualStrings("unchanged", run.field("state").string);
        const live = run.field("live").object;
        try testing.expectEqualStrings("symlink", live.get("kind").?.string);
        try testing.expectEqualStrings("same.conf", live.get("target").?.string);
        try testing.expectEqualStrings("same.conf", run.field("default").object.get("target").?.string);
    }
}

test "etc diff writes the diff to stdout as it is, and the comparison under --json" {
    const testing = std.testing;
    const io = mere.path.currentIo();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = path_buf[0..try tmp.dir.realPath(io, &path_buf)];
    var ctx = mere.Context.init(testing.allocator, root);
    defer ctx.deinit();
    try writeEtcDrift(&ctx, tmp.dir);

    const etc_command = try etc_cmd.createCommand(testing.allocator);
    defer {
        var names = [_][]const u8{ "status", "diff", "apply" };
        for (&names) |name| {
            const sub: *command.Command = @constCast(etc_command.findSubcommand(name).?);
            sub.deinit();
            testing.allocator.destroy(sub);
        }
        etc_command.deinit();
        testing.allocator.destroy(etc_command);
    }
    const diff_cmd = etc_command.findSubcommand("diff").?;

    var expected = try EtcDiffRun.init(&ctx, "myapp/changed.conf");
    defer expected.deinit();
    {
        var capture = CaptureEmitter.init(testing.allocator);
        defer capture.deinit();
        ctx.setEmitter(&capture.emitter);
        var cli = cli_mod.CLI.init(testing.allocator, "mere", &json_test_flags);
        defer cli.deinit();
        var out: std.Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        cli.result_out = &out.writer;
        var probe = command.Command.init(testing.allocator, diff_cmd.meta, diff_cmd.handler);
        defer probe.deinit();
        try cli.registerCommand(&probe);

        try testing.expectEqual(@as(u8, 0), cli.execute(&.{ "mere", "diff", "myapp/changed.conf" }, &ctx));
        // Byte for byte as diff -u wrote it, so it can be fed to patch.
        try testing.expectEqualStrings(payload.rawHuman(&expected.data).?, out.written());
        try testing.expect(std.mem.startsWith(u8, out.written(), "--- "));
        try testing.expectEqual(@as(usize, 0), capture.result_lines);
    }

    var run = try runJsonAt(root, &.{ "mere", "--json", "diff", "myapp/changed.conf" }, diff_cmd.meta, diff_cmd.handler);
    defer run.deinit();
    try testing.expectEqual(@as(u8, 0), run.exit);
    try testing.expectEqualStrings("diff", run.get("command").string);
    const result = run.get("result").object;
    try testing.expectEqualStrings("differing", result.get("state").?.string);
    try testing.expectEqualStrings(expected.field("default").object.get("path").?.string, result.get("default").?.object.get("path").?.string);
    try testing.expect(result.get("diff") == null);
}

/// Free a command made by a `createCommand` and its direct subcommands.
fn destroyCommandTree(cmd: *command.Command) void {
    var it = cmd.subcommands.valueIterator();
    while (it.next()) |sub| {
        const owned: *command.Command = @constCast(sub.*);
        owned.deinit();
        std.testing.allocator.destroy(owned);
    }
    cmd.deinit();
    std.testing.allocator.destroy(cmd);
}

test "key list and key fingerprint return keys as payloads and render them" {
    const testing = std.testing;
    const io = mere.path.currentIo();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = path_buf[0..try tmp.dir.realPath(io, &path_buf)];
    var ctx = mere.Context.init(testing.allocator, root);
    defer ctx.deinit();
    const home = try std.fs.path.join(testing.allocator, &.{ root, "home" });
    defer testing.allocator.free(home);

    const key_command = try key_cmd.createCommand(testing.allocator);
    defer destroyCommandTree(key_command);
    const list = key_command.findSubcommand("list").?;
    const fingerprint = key_command.findSubcommand("fingerprint").?;
    var no_args = types.ParsedArgs.init(testing.allocator);
    defer no_args.deinit();

    {
        const result = try list.handler(&ctx, &no_args);
        var data = result.payload.?;
        defer data.deinit(testing.allocator);
        try testing.expectEqual(@as(usize, 0), data.keys.len);
        var capture = CaptureEmitter.init(testing.allocator);
        defer capture.deinit();
        ctx.setEmitter(&capture.emitter);
        payload.renderHuman(&ctx, .key, &data);
        try testing.expectEqual(@as(usize, 1), capture.result_lines);
        try testing.expectEqualStrings("No keys found", capture.lines.items[0]);
    }

    // Both directories hold a mere.pub: only the JSON tells them apart.
    const system_dir = try std.fs.path.join(testing.allocator, &.{ root, "mere", "keys" });
    defer testing.allocator.free(system_dir);
    const user_dir = try std.fs.path.join(testing.allocator, &.{ home, ".mere", "keys" });
    defer testing.allocator.free(user_dir);
    var fingerprints: [2][]const u8 = undefined;
    for ([_][]const u8{ system_dir, user_dir }, &fingerprints) |dir, *fp| {
        const made = try mere.sign.generateAndSaveKeyPair(&ctx, dir);
        defer testing.allocator.free(made.public_key_path);
        defer testing.allocator.free(made.secret_key_path);
        const public_key = try mere.sign.PublicKey.loadFromFile(&ctx, made.public_key_path);
        fp.* = try public_key.fingerprint(testing.allocator);
    }
    defer for (fingerprints) |fp| testing.allocator.free(fp);
    ctx.home_dir = home;

    {
        const result = try list.handler(&ctx, &no_args);
        var data = result.payload.?;
        defer data.deinit(testing.allocator);
        const keys = data.keys;
        try testing.expectEqual(@as(usize, 2), keys.len);
        try testing.expectEqual(payload.KeySummary.Scope.system, keys[0].scope);
        try testing.expectEqual(payload.KeySummary.Scope.user, keys[1].scope);
        try testing.expectEqualStrings(fingerprints[0], keys[0].fingerprint);
        try testing.expectEqualStrings(fingerprints[1], keys[1].fingerprint);
        try testing.expect(std.mem.startsWith(u8, keys[1].path, user_dir));

        var capture = CaptureEmitter.init(testing.allocator);
        defer capture.deinit();
        ctx.setEmitter(&capture.emitter);
        payload.renderHuman(&ctx, .key, &data);
        try testing.expectEqual(@as(usize, 2), capture.result_lines);
        for (capture.lines.items[0..2], fingerprints) |line, fp| {
            try testing.expect(std.mem.startsWith(u8, line, "mere.pub: "));
            try testing.expectEqualStrings(fp, line["mere.pub: ".len..]);
        }

        var view = try viewOf(&data);
        defer view.deinit();
        const listed = view.value.object.get("keys").?.array.items;
        try testing.expectEqual(@as(usize, 2), listed.len);
        try testing.expectEqualStrings("system", listed[0].object.get("scope").?.string);
        try testing.expectEqualStrings("user", listed[1].object.get("scope").?.string);
        try testing.expectEqualStrings(keys[0].path, listed[0].object.get("path").?.string);
        try testing.expectEqualStrings(fingerprints[0], listed[0].object.get("fingerprint").?.string);
    }

    // A secret key's fingerprint is its public key's.
    for ([_][]const u8{ "mere.pub", "mere.key" }, [_][]const u8{ "public", "secret" }) |name, kind| {
        const key_path = try std.fs.path.join(testing.allocator, &.{ system_dir, name });
        defer testing.allocator.free(key_path);
        var args = try makeArgs(&.{key_path});
        defer args.deinit();
        const result = try fingerprint.handler(&ctx, &args);
        var data = result.payload.?;
        defer data.deinit(testing.allocator);
        try testing.expectEqualStrings(fingerprints[0], data.key_fingerprint.fingerprint);

        var capture = CaptureEmitter.init(testing.allocator);
        defer capture.deinit();
        ctx.setEmitter(&capture.emitter);
        payload.renderHuman(&ctx, .key, &data);
        try testing.expectEqual(@as(usize, 1), capture.result_lines);
        const line = try std.fmt.allocPrint(testing.allocator, "fingerprint: {s}", .{fingerprints[0]});
        defer testing.allocator.free(line);
        try testing.expectEqualStrings(line, capture.lines.items[0]);

        var view = try viewOf(&data);
        defer view.deinit();
        try testing.expectEqualStrings(key_path, view.value.object.get("path").?.string);
        try testing.expectEqualStrings(kind, view.value.object.get("kind").?.string);
        try testing.expectEqualStrings(fingerprints[0], view.value.object.get("fingerprint").?.string);
    }

    // End to end. runJsonAt's context has no home directory, so it sees
    // the system key only.
    {
        var run = try runJsonAt(root, &.{ "mere", "--json", "list" }, list.meta, list.handler);
        defer run.deinit();
        try testing.expectEqual(@as(u8, 0), run.exit);
        const listed = run.get("result").object.get("keys").?.array.items;
        try testing.expectEqual(@as(usize, 1), listed.len);
        try testing.expectEqualStrings("system", listed[0].object.get("scope").?.string);
    }
    const pub_path = try std.fs.path.join(testing.allocator, &.{ system_dir, "mere.pub" });
    defer testing.allocator.free(pub_path);
    var run = try runJsonAt(root, &.{ "mere", "--json", "fingerprint", pub_path }, fingerprint.meta, fingerprint.handler);
    defer run.deinit();
    try testing.expectEqual(@as(u8, 0), run.exit);
    try testing.expectEqualStrings("fingerprint", run.get("command").string);
    try testing.expectEqualStrings(fingerprints[0], run.get("result").object.get("fingerprint").?.string);
}

fn makeWhy(package: []const u8, requested: bool, needed_by: []const []const u8, chains: []const []const []const u8) !*payload.Why {
    const why = try payload.Why.create(std.testing.allocator);
    errdefer why.destroy(std.testing.allocator);
    const a = why.arena.allocator();
    why.profile = "system";
    why.package = package;
    why.version = "1.3.1";
    why.release = 2;
    why.requested = requested;
    why.needed_by = try a.dupe([]const u8, needed_by);
    why.chains = try a.dupe([]const []const u8, chains);
    return why;
}

fn renderLines(ctx: *mere.Context, data: *const payload.Payload, capture: *CaptureEmitter) void {
    capture.clear();
    ctx.setEmitter(&capture.emitter);
    payload.renderHuman(ctx, null, data);
}

test "why renders each chain to a requested package and its view" {
    const testing = std.testing;
    var ctx = mere.Context.init(testing.allocator, "/");
    defer ctx.deinit();
    var capture = CaptureEmitter.init(testing.allocator);
    defer capture.deinit();

    {
        var data: payload.Payload = .{ .why = try makeWhy("zlib", false, &.{ "curl", "python" }, &.{
            &.{ "zlib", "curl", "git" },
            &.{ "zlib", "python" },
        }) };
        defer data.deinit(testing.allocator);
        renderLines(&ctx, &data, &capture);
        const want = [_][]const u8{
            "zlib 1.3.1-2 is a dependency in profile 'system' (not requested)",
            "  needed by curl, needed by git (requested)",
            "  needed by python (requested)",
        };
        try testing.expectEqual(want.len, capture.result_lines);
        for (want, capture.lines.items) |line, got| try testing.expectEqualStrings(line, got);

        var view = try viewOf(&data);
        defer view.deinit();
        const obj = view.value.object;
        try testing.expectEqualStrings("zlib", obj.get("package").?.string);
        try testing.expectEqual(@as(i64, 2), obj.get("release").?.integer);
        try testing.expect(!obj.get("requested").?.bool);
        try testing.expectEqualStrings("python", obj.get("needed_by").?.array.items[1].string);
        const chain = obj.get("chains").?.array.items[0].array.items;
        try testing.expectEqual(@as(usize, 3), chain.len);
        try testing.expectEqualStrings("git", chain[2].string);
        try testing.expect(obj.get("matches_installed").?.bool);
    }
    {
        var data: payload.Payload = .{ .why = try makeWhy("git", true, &.{}, &.{}) };
        defer data.deinit(testing.allocator);
        renderLines(&ctx, &data, &capture);
        try testing.expectEqual(@as(usize, 1), capture.result_lines);
        try testing.expectEqualStrings("git 1.3.1-2 is requested in profile 'system'", capture.lines.items[0]);
    }
    {
        var data: payload.Payload = .{ .why = try makeWhy("orphan", false, &.{}, &.{}) };
        defer data.deinit(testing.allocator);
        renderLines(&ctx, &data, &capture);
        try testing.expectEqual(@as(usize, 2), capture.result_lines);
        try testing.expectEqualStrings("  no requested package needs it", capture.lines.items[1]);
    }
}

const info_test_needs = [_]mere.package_info.Resource{
    .{ .resource = "libc.so", .kind = "elf-needed" },
    .{ .resource = "libz.so.1", .kind = "elf-needed" },
};
const info_test_provides = [_]mere.package_info.Resource{
    .{ .resource = "/usr/bin/openssl", .kind = "bin" },
    .{ .resource = "libssl.so.3", .kind = "elf-soname" },
};

fn makeInfo(offered: ?mere.package_info.Offered, installed: ?mere.package_info.Installed) !*mere.package_info.Info {
    const info = try mere.package_info.Info.create(std.testing.allocator);
    info.name = "openssl";
    info.offered = offered;
    info.installed = installed;
    return info;
}

const info_test_offered: mere.package_info.Offered = .{
    .repository = "mere",
    .version = "3.6.5",
    .release = 1,
    .arch = "x86_64",
    .description = "TLS and general-purpose cryptography library",
    .url = "https://www.openssl.org/",
    .licenses = &.{ "Apache-2.0", "BSD" },
    .source_urls = &.{"https://example.org/openssl-3.6.5.tar.gz"},
    .needs = &info_test_needs,
    .provides = &info_test_provides,
};

test "info renders a package as offered and installed, and its view" {
    const testing = std.testing;
    var ctx = mere.Context.init(testing.allocator, "/");
    defer ctx.deinit();
    var capture = CaptureEmitter.init(testing.allocator);
    defer capture.deinit();

    {
        var data: payload.Payload = .{ .info = try makeInfo(info_test_offered, .{
            .profile = "system",
            .version = "3.6.5",
            .release = 1,
            .requested = true,
            .size = 4404020,
        }) };
        defer data.deinit(testing.allocator);
        renderLines(&ctx, &data, &capture);
        const want = [_][]const u8{
            "openssl 3.6.5-1 (x86_64) from repository mere",
            "  TLS and general-purpose cryptography library",
            "  homepage:  https://www.openssl.org/",
            "  licenses:  Apache-2.0, BSD",
            "  installed: yes, requested, in profile 'system' (4.2 MiB)",
            "  needs:     libc.so, libz.so.1",
            "  provides:  /usr/bin/openssl, libssl.so.3",
        };
        try testing.expectEqual(want.len, capture.result_lines);
        for (want, capture.lines.items) |line, got| try testing.expectEqualStrings(line, got);

        var view = try viewOf(&data);
        defer view.deinit();
        const obj = view.value.object;
        try testing.expectEqualStrings("openssl", obj.get("package").?.string);
        const offered = obj.get("offered").?.object;
        try testing.expectEqualStrings("mere", offered.get("repository").?.string);
        try testing.expectEqualStrings("BSD", offered.get("licenses").?.array.items[1].string);
        try testing.expectEqualStrings("https://example.org/openssl-3.6.5.tar.gz", offered.get("source_urls").?.array.items[0].string);
        const need = offered.get("needs").?.array.items[1].object;
        try testing.expectEqualStrings("libz.so.1", need.get("resource").?.string);
        try testing.expectEqualStrings("elf-needed", need.get("kind").?.string);
        const installed = obj.get("installed").?.object;
        try testing.expectEqual(@as(i64, 4404020), installed.get("size").?.integer);
        try testing.expect(installed.get("requested").?.bool);
        try testing.expectEqual(@as(i64, 0), obj.get("skipped_repositories").?.integer);
    }
    {
        // An older build installed as a dependency, its size unknown, and
        // a build that recorded no description.
        var bare = info_test_offered;
        bare.description = null;
        bare.url = null;
        bare.licenses = &.{};
        bare.provides = &.{};
        var data: payload.Payload = .{ .info = try makeInfo(bare, .{
            .profile = "work",
            .version = "3.6.4",
            .release = 2,
            .requested = false,
            .size = null,
        }) };
        defer data.deinit(testing.allocator);
        renderLines(&ctx, &data, &capture);
        const want = [_][]const u8{
            "openssl 3.6.5-1 (x86_64) from repository mere",
            "  installed: 3.6.4-2, a dependency, in profile 'work'",
            "  needs:     libc.so, libz.so.1",
        };
        try testing.expectEqual(want.len, capture.result_lines);
        for (want, capture.lines.items) |line, got| try testing.expectEqualStrings(line, got);

        var view = try viewOf(&data);
        defer view.deinit();
        const offered = view.value.object.get("offered").?.object;
        try testing.expect(offered.get("description").? == .null);
        try testing.expect(view.value.object.get("installed").?.object.get("size").? == .null);
    }
    {
        var data: payload.Payload = .{ .info = try makeInfo(info_test_offered, null) };
        defer data.deinit(testing.allocator);
        renderLines(&ctx, &data, &capture);
        try testing.expectEqualStrings("  installed: no", capture.lines.items[4]);
        var view = try viewOf(&data);
        defer view.deinit();
        try testing.expect(view.value.object.get("installed").? == .null);
    }
    {
        // Installed, but no repository that could be read offers it.
        const info = try makeInfo(null, .{ .profile = "system", .version = "3.6.5", .release = 1, .requested = true, .size = 512 });
        info.skipped_repositories = 1;
        var data: payload.Payload = .{ .info = info };
        defer data.deinit(testing.allocator);
        renderLines(&ctx, &data, &capture);
        const want = [_][]const u8{
            "openssl 3.6.5-1: no repository that could be read offers it",
            "  installed: yes, requested, in profile 'system' (512 B)",
        };
        try testing.expectEqual(want.len, capture.result_lines);
        for (want, capture.lines.items) |line, got| try testing.expectEqualStrings(line, got);
        var view = try viewOf(&data);
        defer view.deinit();
        try testing.expect(view.value.object.get("offered").? == .null);
        try testing.expectEqual(@as(i64, 1), view.value.object.get("skipped_repositories").?.integer);
    }
}

test "info refuses a missing package name and declares its result" {
    const testing = std.testing;
    var ctx = mere.Context.init(testing.allocator, "/");
    defer ctx.deinit();
    const cmd = try info_cmd.createCommand(testing.allocator);
    defer destroyCommandTree(cmd);
    try testing.expectEqual(payload.Tag.info, cmd.meta.result.?);
    var no_args = types.ParsedArgs.init(testing.allocator);
    defer no_args.deinit();
    try testing.expectError(mere.errors.MereError.MissingArgument, cmd.handler(&ctx, &no_args));
}

/// Run `mere why` on `name` in `profile` and expect it to fail with
/// `code`, its message starting with `summary`.
fn expectWhyFailure(ctx: *mere.Context, profile: []const u8, name: []const u8, code: mere.errors.Code, summary: []const u8) !void {
    const testing = std.testing;
    var args = try makeArgs(&.{name});
    defer args.deinit();
    try args.flags.put("profile", .{ .string = profile });
    const result = try why_cmd.handleWhy(ctx, &args);
    defer freeResult(result);
    try testing.expect(!result.success);
    try testing.expectEqual(code.class().exitCode(), result.exit_code);
    // The recorded code, else the error's own, as the CLI decides it.
    const record = ctx.getDiagnosticContext();
    try testing.expectEqual(code, record.code orelse mere.errors.Code.of(record.err.?));
    try testing.expect(std.mem.startsWith(u8, result.message.?, summary));
}

test "why says what is missing before it resolves anything" {
    const testing = std.testing;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(mere.path.currentIo(), &path_buf);
    var ctx = mere.Context.init(testing.allocator, path_buf[0..root_len]);
    defer ctx.deinit();

    // The root has no repositories, so reaching the resolver would fail
    // differently: each of these is decided from the profile alone.
    try expectWhyFailure(&ctx, "work", "zlib", .profile_not_found, "profile not found: \"work\"");

    const profile_dir = try std.fs.path.join(testing.allocator, &.{ ctx.root_path, "mere", "profiles", "system" });
    defer testing.allocator.free(profile_dir);
    try mere.path.ensureDirExists(profile_dir);
    try expectWhyFailure(&ctx, "system", "zlib", .no_generation, "profile has nothing installed");

    const gen_path = try std.fs.path.join(testing.allocator, &.{ profile_dir, "gen-1" });
    defer testing.allocator.free(gen_path);
    try writeProfileManifest(&ctx, gen_path, 1, &.{.{ .name = "busybox", .version = "1.36.1", .release = 4 }});
    var profile_handle = try std.Io.Dir.openDirAbsolute(mere.path.currentIo(), profile_dir, .{});
    defer profile_handle.close(mere.path.currentIo());
    try profile_handle.symLink(mere.path.currentIo(), "gen-1", mere.generation.CURRENT_SYMLINK, .{});
    try expectWhyFailure(&ctx, "system", "zlib", .package_not_found, "package is not installed: \"zlib\" - in profile 'system'");
}

test "why refuses a missing package name and declares its result" {
    const testing = std.testing;
    var ctx = mere.Context.init(testing.allocator, "/");
    defer ctx.deinit();
    const cmd = try why_cmd.createCommand(testing.allocator);
    defer destroyCommandTree(cmd);
    try testing.expectEqual(payload.Tag.why, cmd.meta.result.?);
    var no_args = types.ParsedArgs.init(testing.allocator);
    defer no_args.deinit();
    try testing.expectError(mere.errors.MereError.MissingArgument, cmd.handler(&ctx, &no_args));
}

/// Stands in for every s6-rc command: each succeeds and prints a line.
fn fakeS6Rc(allocator: std.mem.Allocator, _: []const []const u8) anyerror!std.process.RunResult {
    const stdout = try allocator.dupe(u8, "output\n");
    errdefer allocator.free(stdout);
    return .{ .term = .{ .exited = 0 }, .stdout = stdout, .stderr = try allocator.dupe(u8, "") };
}

test "status returns the services an s6-rc provider reports, owning every name" {
    const testing = std.testing;
    const io = mere.path.currentIo();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = path_buf[0..try tmp.dir.realPath(io, &path_buf)];
    var ctx = mere.Context.init(testing.allocator, root);
    defer ctx.deinit();
    var cfg = mere.config.Config.init(&ctx, testing.allocator);
    cfg.init_provider = .s6rc;
    ctx.configuration = cfg;

    try tmp.dir.createDirPath(io, "pkg/beta");
    try tmp.dir.createDirPath(io, "pkg/alpha");
    try tmp.dir.createDirPath(io, "admin");
    const pkg_dir = try std.fs.path.join(testing.allocator, &.{ root, "pkg" });
    defer testing.allocator.free(pkg_dir);
    const admin_dir = try std.fs.path.join(testing.allocator, &.{ root, "admin" });
    defer testing.allocator.free(admin_dir);
    mere.s6rc.setSourceDirsForTest(pkg_dir, admin_dir);
    defer mere.s6rc.setSourceDirsForTest(null, null);
    mere.s6rc.setRunnerForTest(fakeS6Rc);
    defer mere.s6rc.setRunnerForTest(null);

    const cmds = try service_cmd.createCommands(testing.allocator);
    defer for (cmds) |cmd| destroyCommandTree(cmd);
    const status = for (cmds) |cmd| {
        if (std.mem.eql(u8, cmd.meta.name, "status")) break cmd;
    } else unreachable;
    try testing.expectEqual(payload.Tag.service_status, status.meta.result.?);

    {
        var no_args = types.ParsedArgs.init(testing.allocator);
        defer no_args.deinit();
        const result = try status.handler(&ctx, &no_args);
        var data = result.payload.?;
        defer data.deinit(testing.allocator);
        const entries = data.service_status.list;
        try testing.expectEqual(@as(usize, 2), entries.len);
        try testing.expectEqualStrings("alpha", entries[0].name);
        try testing.expectEqualStrings("beta", entries[1].name);
    }

    // The name is copied out of the arguments, which are freed first here,
    // as they may be before the CLI renders the payload.
    var args = try makeArgs(&.{"alpha"});
    const name_arg = args.positional[0];
    const result = status.handler(&ctx, &args) catch |err| {
        args.deinit();
        return err;
    };
    var data = result.payload.?;
    defer data.deinit(testing.allocator);
    try testing.expect(data.service_status.detail.name.ptr != name_arg.ptr);
    args.deinit();
    try testing.expectEqualStrings("alpha", data.service_status.detail.name);

    var view = try viewOf(&data);
    defer view.deinit();
    const listed = view.value.object.get("services").?.array.items;
    try testing.expectEqual(@as(usize, 1), listed.len);
    try testing.expectEqualStrings("alpha", listed[0].object.get("name").?.string);
    try testing.expect(listed[0].object.get("detail").? == .object);
}

// The handler cannot choose what a provider reports, so these build the
// payloads to check every field's rendering.
test "status renders the service list and its view" {
    const testing = std.testing;
    var ctx = mere.Context.init(testing.allocator, "/");
    defer ctx.deinit();

    const entries = try testing.allocator.alloc(mere.services.ListEntry, 2);
    entries[0] = .{ .name = try testing.allocator.dupe(u8, "dhcpcd"), .boot_state = .enabled, .state = "up" };
    entries[1] = .{ .name = try testing.allocator.dupe(u8, "sshd"), .boot_state = .disabled, .state = "-" };
    var data: payload.Payload = .{ .service_status = .{ .list = entries } };
    defer data.deinit(testing.allocator);

    var capture = CaptureEmitter.init(testing.allocator);
    defer capture.deinit();
    ctx.setEmitter(&capture.emitter);
    payload.renderHuman(&ctx, .service, &data);
    try testing.expectEqual(@as(usize, 4), capture.result_lines);
    try testing.expectEqualStrings("Service                 Status        OnBoot", capture.lines.items[0]);
    try testing.expectEqualStrings("dhcpcd                  up            enabled", capture.lines.items[2]);
    try testing.expectEqualStrings("sshd                    -             disabled", capture.lines.items[3]);

    var view = try viewOf(&data);
    defer view.deinit();
    const listed = view.value.object.get("services").?.array.items;
    try testing.expectEqual(@as(usize, 2), listed.len);
    try testing.expectEqualStrings("dhcpcd", listed[0].object.get("name").?.string);
    try testing.expectEqualStrings("up", listed[0].object.get("state").?.string);
    try testing.expectEqualStrings("enabled", listed[0].object.get("boot").?.string);
    try testing.expect(listed[0].object.get("detail").? == .null);
    try testing.expectEqualStrings("disabled", listed[1].object.get("boot").?.string);
}

test "status renders one service's detail and its view" {
    const testing = std.testing;
    const allocator = testing.allocator;
    var ctx = mere.Context.init(allocator, "/");
    defer ctx.deinit();

    var detail: mere.services.StatusDetail = .{
        .name = try allocator.dupe(u8, "sshd"),
        .kind = .daemon,
        .boot_state = .essential,
        .state = try allocator.dupe(u8, "up (pid 42) 9 seconds"),
        .dependencies = .empty,
        .pipeline = try allocator.dupe(u8, "sshd-pipeline"),
        .log_dir = try allocator.dupe(u8, "/var/log/sshd"),
    };
    for ([_][]const u8{ "network", "mount-var" }) |dep| try detail.dependencies.append(allocator, try allocator.dupe(u8, dep));
    var data: payload.Payload = .{ .service_status = .{ .detail = detail } };
    defer data.deinit(allocator);

    var capture = CaptureEmitter.init(allocator);
    defer capture.deinit();
    ctx.setEmitter(&capture.emitter);
    payload.renderHuman(&ctx, .service, &data);
    const want = [_][]const u8{
        "  Service: sshd",
        "     Type: longrun",
        "   OnBoot: essential",
        "   Status: up (pid 42) 9 seconds",
        "  Depends: network",
        "         : mount-var",
        " Pipeline: sshd-pipeline",
        "     Logs: /var/log/sshd",
    };
    try testing.expectEqual(want.len, capture.result_lines);
    for (want, capture.lines.items) |line, got| try testing.expectEqualStrings(line, got);

    var view = try viewOf(&data);
    defer view.deinit();
    const listed = view.value.object.get("services").?.array.items;
    try testing.expectEqual(@as(usize, 1), listed.len);
    const service = listed[0].object;
    try testing.expectEqualStrings("sshd", service.get("name").?.string);
    try testing.expectEqualStrings("essential", service.get("boot").?.string);
    const shown = service.get("detail").?.object;
    try testing.expectEqualStrings("daemon", shown.get("kind").?.string);
    try testing.expectEqualStrings("mount-var", shown.get("dependencies").?.array.items[1].string);
    try testing.expectEqualStrings("sshd-pipeline", shown.get("pipeline").?.string);
    try testing.expectEqualStrings("/var/log/sshd", shown.get("logs").?.string);

    // A oneshot shows no pipeline or logs, even if the provider gave them.
    capture.clear();
    data.service_status.detail.kind = .oneshot;
    payload.renderHuman(&ctx, .service, &data);
    try testing.expectEqual(@as(usize, 6), capture.result_lines);
    try testing.expectEqualStrings("     Type: oneshot", capture.lines.items[1]);
}

test "generation list returns each generation's state as a payload and renders it" {
    const testing = std.testing;
    const io = mere.path.currentIo();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &path_buf);
    var ctx = mere.Context.init(testing.allocator, path_buf[0..root_len]);
    defer ctx.deinit();

    var args = types.ParsedArgs.init(testing.allocator);
    defer args.deinit();

    // A profile with no generations yet.
    try tmp.dir.createDirPath(io, "mere/profiles/system");
    {
        var result = try generation_cmd.handleList(&ctx, &args);
        try testing.expect(result.message == null);
        try testing.expectEqual(@as(usize, 0), result.payload.?.generations.list.len);
        var capture = CaptureEmitter.init(testing.allocator);
        defer capture.deinit();
        ctx.setEmitter(&capture.emitter);
        payload.renderHuman(&ctx, .generation, &result.payload.?);
        try testing.expectEqual(@as(usize, 1), capture.result_lines);
        try testing.expectEqualStrings("No generations found", capture.lines.items[0]);
        var view = try viewOf(&result.payload.?);
        defer view.deinit();
        try testing.expectEqualStrings("system", view.value.object.get("profile").?.string);
        try testing.expectEqual(@as(usize, 0), view.value.object.get("generations").?.array.items.len);
        result.payload.?.deinit(testing.allocator);
    }

    // gen-3 is current, gen-1 is rooted and kept, gen-2 is neither.
    const profile_dir = try std.fs.path.join(testing.allocator, &.{ ctx.root_path, "mere", "profiles", "system" });
    defer testing.allocator.free(profile_dir);
    for ([_]u32{ 3, 1, 2 }) |number| {
        const gen_path = try std.fmt.allocPrint(testing.allocator, "{s}/gen-{d}", .{ profile_dir, number });
        defer testing.allocator.free(gen_path);
        try writeProfileManifest(&ctx, gen_path, number, &.{.{ .name = "zlib", .version = "1.3.1", .release = 1 }});
    }
    try tmp.dir.symLink(io, "gen-3", "mere/profiles/system/" ++ mere.generation.CURRENT_SYMLINK, .{});
    try tmp.dir.writeFile(io, .{ .sub_path = "mere/profiles/system/gen-1/" ++ mere.gcroots.KEEP_MARKER, .data = "" });
    try tmp.dir.createDirPath(io, "mere/gc-roots/profiles/system/kept");
    try tmp.dir.symLink(io, "/nowhere", "mere/gc-roots/profiles/system/kept/gen-1", .{});

    const result = try generation_cmd.handleList(&ctx, &args);
    try testing.expect(result.message == null);
    var data = result.payload.?;
    defer data.deinit(testing.allocator);
    const generations = data.generations.list;
    try testing.expectEqual(@as(usize, 3), generations.len);
    try testing.expectEqual(payload.GenerationSummary{ .number = 1, .current = false, .rooted = true, .kept = true }, generations[0]);
    try testing.expectEqual(payload.GenerationSummary{ .number = 2, .current = false, .rooted = false, .kept = false }, generations[1]);
    try testing.expectEqual(payload.GenerationSummary{ .number = 3, .current = true, .rooted = false, .kept = false }, generations[2]);

    var capture = CaptureEmitter.init(testing.allocator);
    defer capture.deinit();
    ctx.setEmitter(&capture.emitter);
    payload.renderHuman(&ctx, .generation, &data);
    const expected = [_][]const u8{
        "Generations for profile 'system':",
        "  gen-1 [RK]",
        "  gen-2",
        "  gen-3 [*]",
        "Legend: * = current, R = rooted (GC protected), K = explicitly kept",
    };
    try testing.expectEqual(expected.len, capture.result_lines);
    for (expected, capture.lines.items[0..expected.len]) |want, got| try testing.expectEqualStrings(want, got);

    var view = try viewOf(&data);
    defer view.deinit();
    const listed = view.value.object.get("generations").?.array.items;
    try testing.expectEqual(@as(usize, 3), listed.len);
    const first = listed[0].object;
    try testing.expectEqual(@as(i64, 1), first.get("number").?.integer);
    try testing.expect(!first.get("current").?.bool);
    try testing.expect(first.get("rooted").?.bool);
    try testing.expect(first.get("kept").?.bool);
    try testing.expect(listed[2].object.get("current").?.bool);
}

test "generation list -p lists a named profile's generations" {
    const testing = std.testing;
    const io = mere.path.currentIo();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &path_buf);
    var ctx = mere.Context.init(testing.allocator, path_buf[0..root_len]);
    defer ctx.deinit();
    try tmp.dir.createDirPath(io, "mere/store");

    var args = types.ParsedArgs.init(testing.allocator);
    defer args.deinit();
    try args.flags.put("profile", .{ .string = "dev" });

    // Not there yet.
    {
        const result = try generation_cmd.handleList(&ctx, &args);
        defer freeResult(result);
        try testing.expect(!result.success);
        try testing.expect(result.payload == null);
    }

    const profile_dir = try std.fs.path.join(testing.allocator, &.{ ctx.root_path, "mere", "profiles", "dev" });
    defer testing.allocator.free(profile_dir);
    for ([_]u32{ 1, 2 }) |number| {
        const gen_path = try std.fmt.allocPrint(testing.allocator, "{s}/gen-{d}", .{ profile_dir, number });
        defer testing.allocator.free(gen_path);
        try writeProfileManifest(&ctx, gen_path, number, &.{.{ .name = "zlib", .version = "1.3.1", .release = 1 }});
    }
    try tmp.dir.symLink(io, "gen-1", "mere/profiles/dev/" ++ mere.generation.CURRENT_SYMLINK, .{});
    try tmp.dir.writeFile(io, .{ .sub_path = "mere/profiles/dev/gen-1/" ++ mere.gcroots.KEEP_MARKER, .data = "" });

    const result = try generation_cmd.handleList(&ctx, &args);
    try testing.expect(result.message == null);
    var data = result.payload.?;
    defer data.deinit(testing.allocator);
    try testing.expectEqualSlices(payload.GenerationSummary, &.{
        .{ .number = 1, .current = true, .rooted = true, .kept = true },
        .{ .number = 2, .current = false, .rooted = true, .kept = false },
    }, data.generations.list);

    var capture = CaptureEmitter.init(testing.allocator);
    defer capture.deinit();
    ctx.setEmitter(&capture.emitter);
    payload.renderHuman(&ctx, .generation, &data);
    try testing.expectEqualStrings("Generations for profile 'dev':", capture.lines.items[0]);
    try testing.expectEqualStrings("  gen-1 [*RK]", capture.lines.items[1]);

    var view = try viewOf(&data);
    defer view.deinit();
    try testing.expectEqualStrings("dev", view.value.object.get("profile").?.string);

    // A name that would leave the profiles directory is refused.
    try args.flags.put("profile", .{ .string = ".." });
    const refused = try generation_cmd.handleList(&ctx, &args);
    defer freeResult(refused);
    try testing.expect(!refused.success);
    try testing.expect(refused.payload == null);
}

const HistoryPackage = struct { name: []const u8, version: []const u8, release: u32, hash: u8 = 'a' };

/// A generation whose manifest records when it was made and its parent.
fn writeHistoryGeneration(ctx: *mere.Context, profile_dir: []const u8, number: u32, created_at: u64, parent: ?u32, packages: []const HistoryPackage) !void {
    const gen_path = try std.fmt.allocPrint(ctx.allocator, "{s}/gen-{d}", .{ profile_dir, number });
    defer ctx.allocator.free(gen_path);
    var gen_dir = try mere.path.makePathAndOpenDir(gen_path);
    gen_dir.close(mere.path.currentIo());

    var manifest = mere.generation.GenerationManifest.init(ctx.allocator, number);
    defer manifest.deinit();
    manifest.created_at = created_at;
    manifest.parent_generation = parent;
    for (packages) |pkg| {
        var hash_buf: [64]u8 = undefined;
        @memset(&hash_buf, pkg.hash);
        const hash: []const u8 = &hash_buf;
        const store_path = try ctx.allocator.print("/mere/store/{s}-{s}-{s}", .{ hash, pkg.name, pkg.version });
        defer ctx.allocator.free(store_path);
        try manifest.addPackage(pkg.name, pkg.version, pkg.release, "x86_64", store_path, hash);
    }
    try mere.generation.writeManifest(ctx, gen_path, &manifest);
}

test "store clean names the manifest that keeps it from a named profile" {
    const testing = std.testing;
    const io = mere.path.currentIo();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &path_buf);
    var ctx = mere.Context.init(testing.allocator, path_buf[0..root_len]);
    defer ctx.deinit();
    var capture = CaptureEmitter.init(testing.allocator);
    defer capture.deinit();
    ctx.setEmitter(&capture.emitter);
    try tmp.dir.createDirPath(io, "mere/store");

    // One to keep something, one with a link for a manifest and one with a
    // manifest that is not valid.
    for ([_][]const u8{ "good", "linked", "invalid" }) |name| {
        const profile_dir = try std.fs.path.join(testing.allocator, &.{ ctx.root_path, "mere", "profiles", name });
        defer testing.allocator.free(profile_dir);
        for ([_]u32{ 1, 2 }) |number| try writeHistoryGeneration(&ctx, profile_dir, number, 1700000000, null, &.{.{ .name = "curl", .version = "8.0", .release = 1, .hash = 'a' }});
        var dir = try std.Io.Dir.openDirAbsolute(io, profile_dir, .{});
        defer dir.close(io);
        try dir.symLink(io, "gen-2", "current", .{});
    }
    const manifest = mere.generation.MANIFEST_FILENAME;
    try tmp.dir.deleteFile(io, "mere/profiles/linked/gen-1/" ++ manifest);
    try tmp.dir.symLink(io, "../gen-2/" ++ manifest, "mere/profiles/linked/gen-1/" ++ manifest, .{});
    try tmp.dir.writeFile(io, .{ .sub_path = "mere/profiles/invalid/gen-1/" ++ manifest, .data = "" });

    var result = try mere.gc.collectGarbage(&ctx, .{ .dry_run = true });
    defer result.deinit();
    try testing.expect(capture.contains("/profiles/linked cannot be read safely (gen-1/" ++ manifest ++ ": the generation manifest is not a regular file"));
    try testing.expect(capture.contains("/profiles/invalid: a manifest cannot be read (gen-1/" ++ manifest ++ ": the generation manifest is empty)"));
    try testing.expect(ctx.diagnostic_context == null);
}

test "history shows each generation's date and changes against the one it was made from" {
    const testing = std.testing;
    const io = mere.path.currentIo();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &path_buf);
    const root = path_buf[0..root_len];
    var ctx = mere.Context.init(testing.allocator, root);
    defer ctx.deinit();
    try tmp.dir.createDirPath(io, "mere/store");

    var args = types.ParsedArgs.init(testing.allocator);
    defer args.deinit();

    // No system profile yet: an empty history, not a failure.
    {
        var result = try history_cmd.handleHistory(&ctx, &args);
        defer result.payload.?.deinit(testing.allocator);
        try testing.expect(result.success);
        try testing.expectEqual(@as(usize, 0), result.payload.?.history.entries.len);
        var capture = CaptureEmitter.init(testing.allocator);
        defer capture.deinit();
        ctx.setEmitter(&capture.emitter);
        payload.renderHuman(&ctx, .generation, &result.payload.?);
        try testing.expectEqualStrings("Profile 'system' has no generations", capture.lines.items[0]);
    }

    // gen-2 was made from gen-1; then gen-1 was activated again and gen-3
    // made from it. gen-4's manifest cannot be parsed.
    const profile_dir = try std.fs.path.join(testing.allocator, &.{ root, "mere", "profiles", "system" });
    defer testing.allocator.free(profile_dir);
    try writeHistoryGeneration(&ctx, profile_dir, 1, 1700000000, null, &.{
        .{ .name = "zlib", .version = "1.3.1", .release = 1 },
        .{ .name = "busybox", .version = "1.36", .release = 1 },
    });
    try writeHistoryGeneration(&ctx, profile_dir, 2, 1700003600, 1, &.{
        .{ .name = "zlib", .version = "1.3.1", .release = 2 },
        .{ .name = "busybox", .version = "1.36", .release = 1 },
        .{ .name = "jq", .version = "1.7", .release = 1 },
    });
    try writeHistoryGeneration(&ctx, profile_dir, 3, 1700090000, 1, &.{
        .{ .name = "zlib", .version = "1.3.1", .release = 1, .hash = 'b' },
    });
    try tmp.dir.createDirPath(io, "mere/profiles/system/gen-4");
    try tmp.dir.writeFile(io, .{ .sub_path = "mere/profiles/system/gen-4/" ++ mere.generation.MANIFEST_FILENAME, .data = "not a manifest {" });
    try tmp.dir.symLink(io, "gen-3", "mere/profiles/system/" ++ mere.generation.CURRENT_SYMLINK, .{});

    const result = try history_cmd.handleHistory(&ctx, &args);
    try testing.expect(result.success);
    var data = result.payload.?;
    defer data.deinit(testing.allocator);
    const entries = data.history.entries;
    try testing.expectEqual(@as(usize, 4), entries.len);
    try testing.expectEqual(@as(?u32, null), entries[0].base);
    try testing.expectEqual(@as(?usize, 2), entries[0].packages);
    try testing.expectEqual(@as(?u32, 1), entries[1].base);
    try testing.expectEqual(@as(usize, 2), entries[1].changes.len);
    try testing.expectEqual(@as(?u32, 1), entries[2].base);
    try testing.expect(entries[2].current);
    try testing.expect(!entries[1].current);
    try testing.expectEqual(@as(?u64, null), entries[3].created_at);
    try testing.expect(entries[3].problem != null);

    var capture = CaptureEmitter.init(testing.allocator);
    defer capture.deinit();
    ctx.setEmitter(&capture.emitter);
    payload.renderHuman(&ctx, .generation, &data);
    const expected = [_][]const u8{
        "History of profile 'system':",
        "  gen-1  2023-11-14 22:13 UTC  2 packages",
        "  gen-2  2023-11-14 23:13 UTC  +jq 1.7-1, ~zlib 1.3.1-1 -> 1.3.1-2",
        "  gen-3 (current)  2023-11-15 23:13 UTC  -busybox 1.36-1, ~zlib 1.3.1-1 (rebuilt) (from gen-1)",
        "  gen-4  its manifest is not valid",
    };
    try testing.expectEqual(expected.len, capture.result_lines);
    for (expected, capture.lines.items[0..expected.len]) |want, got| try testing.expectEqualStrings(want, got);

    // The same through the CLI with --json.
    var run = try runJsonAt(root, &.{ "mere", "--json", "history" }, history_cmd.meta, history_cmd.handleHistory);
    defer run.deinit();
    try testing.expectEqual(@as(u8, 0), run.exit);
    try testing.expectEqual(@as(usize, 0), run.result_lines);
    const view = run.get("result").object;
    try testing.expectEqualStrings("system", view.get("profile").?.string);
    try testing.expect(!view.get("single_root").?.bool);
    try testing.expect(view.get("problem").? == .null);
    const listed = view.get("entries").?.array.items;
    try testing.expectEqual(@as(usize, 4), listed.len);
    const third = listed[2].object;
    try testing.expectEqual(@as(i64, 3), third.get("number").?.integer);
    try testing.expect(third.get("current").?.bool);
    try testing.expectEqual(@as(i64, 1700090000), third.get("created_at").?.integer);
    try testing.expectEqual(@as(i64, 1), third.get("base").?.integer);
    const removed = third.get("changes").?.array.items[0].object;
    try testing.expectEqualStrings("busybox", removed.get("package").?.string);
    try testing.expectEqualStrings("removed", removed.get("kind").?.string);
    try testing.expectEqualStrings("1.36", removed.get("from").?.object.get("version").?.string);
    try testing.expect(removed.get("to").? == .null);
    try testing.expect(listed[0].object.get("base").? == .null);
    try testing.expect(listed[3].object.get("created_at").? == .null);
    try testing.expectEqualStrings("its manifest is not valid", listed[3].object.get("problem").?.string);
}

test "history names six changes, counts the rest and names a base other than the generation before" {
    const testing = std.testing;
    var ctx = mere.Context.init(testing.allocator, "/test");
    defer ctx.deinit();

    const history = try mere.history.History.create(testing.allocator);
    var data: payload.Payload = .{ .history = history };
    defer data.deinit(testing.allocator);
    const a = history.arena.allocator();
    history.profile = "dev";
    const changes = try a.alloc(mere.history.Change, 7);
    for (changes, 0..) |*change, i| change.* = .{
        .package = try std.fmt.allocPrint(a, "p{d}", .{i}),
        .kind = .added,
        .from = null,
        .to = .{ .version = "1", .release = 1 },
    };
    // gen-3 cannot be read, so gen-4 is compared with gen-2.
    history.entries = try a.dupe(mere.history.Entry, &.{
        .{ .number = 2, .current = false, .created_at = 1700000000, .packages = 0, .base = null, .changes = &.{}, .problem = null },
        .{ .number = 3, .current = false, .created_at = null, .packages = null, .base = null, .changes = &.{}, .problem = "its manifest is not valid" },
        .{ .number = 4, .current = true, .created_at = 1700000000, .packages = 7, .base = 2, .changes = changes, .problem = null },
        // A damaged manifest's time past what a date can show.
        .{ .number = 5, .current = false, .created_at = 99999999999999, .packages = 7, .base = 4, .changes = &.{}, .problem = null },
        .{ .number = 6, .current = false, .created_at = 253402300799, .packages = 7, .base = 5, .changes = &.{}, .problem = null },
    });

    var capture = CaptureEmitter.init(testing.allocator);
    defer capture.deinit();
    ctx.setEmitter(&capture.emitter);
    payload.renderHuman(&ctx, .generation, &data);
    const expected = [_][]const u8{
        "History of profile 'dev':",
        "  gen-2  2023-11-14 22:13 UTC  0 packages",
        "  gen-3  its manifest is not valid",
        "  gen-4 (current)  2023-11-14 22:13 UTC  +p0 1-1, +p1 1-1, +p2 1-1, +p3 1-1, +p4 1-1, +p5 1-1, and 1 more (from gen-2)",
        "  gen-5  99999999999999 seconds after 1970  no package changes",
        "  gen-6  9999-12-31 23:59 UTC  no package changes",
    };
    try testing.expectEqual(expected.len, capture.result_lines);
    for (expected, capture.lines.items[0..expected.len]) |want, got| try testing.expectEqualStrings(want, got);

    // A broken profile whose generations are gone still says why.
    capture.clear();
    history.entries = &.{};
    history.problem = "it has generations but no 'current'";
    payload.renderHuman(&ctx, .generation, &data);
    try testing.expectEqual(@as(usize, 2), capture.result_lines);
    try testing.expectEqualStrings("Profile 'dev' has no generations", capture.lines.items[0]);
    try testing.expectEqualStrings("  no generation is active: it has generations but no 'current'", capture.lines.items[1]);
}

test "history marks a system generation current only when 'current' names it" {
    const testing = std.testing;
    const io = mere.path.currentIo();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &path_buf);
    var ctx = mere.Context.init(testing.allocator, path_buf[0..root_len]);
    defer ctx.deinit();
    try tmp.dir.createDirPath(io, "mere/store");
    var args = types.ParsedArgs.init(testing.allocator);
    defer args.deinit();

    // A first publish stopped before `current`: a named profile would
    // read gen-1 as active (rule 4); the system profile has none active.
    const profile_dir = try std.fs.path.join(testing.allocator, &.{ ctx.root_path, "mere", "profiles", "system" });
    defer testing.allocator.free(profile_dir);
    try writeHistoryGeneration(&ctx, profile_dir, 1, 1700000000, null, &.{});
    var result = try history_cmd.handleHistory(&ctx, &args);
    defer result.payload.?.deinit(testing.allocator);
    const history = result.payload.?.history;
    try testing.expectEqual(@as(usize, 1), history.entries.len);
    try testing.expect(!history.entries[0].current);
    try testing.expect(history.problem == null);

    // A `current` that names no generation: none active, and why. gen-2
    // has lost its manifest: it is listed with the reason, not left out,
    // and gen-3, made from it, is compared with gen-1 instead.
    try tmp.dir.symLink(io, "nowhere", "mere/profiles/system/" ++ mere.generation.CURRENT_SYMLINK, .{});
    try tmp.dir.createDirPath(io, "mere/profiles/system/gen-2");
    try writeHistoryGeneration(&ctx, profile_dir, 3, 1700003600, 2, &.{});
    var broken = try history_cmd.handleHistory(&ctx, &args);
    defer broken.payload.?.deinit(testing.allocator);
    const read = broken.payload.?.history;
    try testing.expectEqualStrings("its 'current' is not a link to a generation directory", read.problem.?);
    try testing.expectEqual(@as(usize, 3), read.entries.len);
    for (read.entries) |entry| try testing.expect(!entry.current);
    try testing.expectEqual(@as(u32, 2), read.entries[1].number);
    try testing.expectEqualStrings("it has no manifest", read.entries[1].problem.?);
    try testing.expectEqual(@as(?u32, 1), read.entries[2].base);
}

test "history lists an unreadable highest manifest with its reason when there is no current" {
    const testing = std.testing;
    if (std.os.linux.geteuid() == 0) return error.SkipZigTest;
    const io = mere.path.currentIo();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &path_buf);
    var ctx = mere.Context.init(testing.allocator, path_buf[0..root_len]);
    defer ctx.deinit();
    try tmp.dir.createDirPath(io, "mere/store");
    var args = types.ParsedArgs.init(testing.allocator);
    defer args.deinit();
    try args.flags.put("profile", .{ .string = "dev" });

    const profile_dir = try std.fs.path.join(testing.allocator, &.{ ctx.root_path, "mere", "profiles", "dev" });
    defer testing.allocator.free(profile_dir);
    try writeHistoryGeneration(&ctx, profile_dir, 1, 1700000000, null, &.{});
    try writeHistoryGeneration(&ctx, profile_dir, 2, 1700003600, 1, &.{});
    var manifest = try tmp.dir.openFile(io, "mere/profiles/dev/gen-2/" ++ mere.generation.MANIFEST_FILENAME, .{});
    defer manifest.close(io);
    try manifest.setPermissions(io, .fromMode(0o000));

    var result = try history_cmd.handleHistory(&ctx, &args);
    defer result.payload.?.deinit(testing.allocator);
    const history = result.payload.?.history;
    try testing.expectEqual(@as(usize, 2), history.entries.len);
    try testing.expect(history.entries[0].problem == null);
    try testing.expectEqualStrings("its manifest could not be read: permission denied", history.entries[1].problem.?);
    // Read as the rules read it: two generations and no `current` is broken.
    try testing.expectEqualStrings("it has generations but no 'current'", history.problem.?);
    // It is told in the history, and is no failure of the command.
    try testing.expect(ctx.diagnostic_context == null);
}

test "history -p reads a named profile, in either layout" {
    const testing = std.testing;
    const io = mere.path.currentIo();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &path_buf);
    var ctx = mere.Context.init(testing.allocator, path_buf[0..root_len]);
    defer ctx.deinit();
    try tmp.dir.createDirPath(io, "mere/store");

    var args = types.ParsedArgs.init(testing.allocator);
    defer args.deinit();
    try args.flags.put("profile", .{ .string = "dev" });

    // Not there: a failure, unlike the system profile.
    {
        const result = try history_cmd.handleHistory(&ctx, &args);
        defer freeResult(result);
        try testing.expect(!result.success);
        try testing.expect(result.payload == null);
        try testing.expectEqual(mere.errors.Code.profile_not_found, result.failure.?.code);
    }

    // The single-root layout has no history yet.
    const profile_dir = try std.fs.path.join(testing.allocator, &.{ ctx.root_path, "mere", "profiles", "dev" });
    defer testing.allocator.free(profile_dir);
    const root_dir = try std.fs.path.join(testing.allocator, &.{ profile_dir, "root" });
    defer testing.allocator.free(root_dir);
    try writeProfileManifest(&ctx, root_dir, null, &.{.{ .name = "zlib", .version = "1.3.1", .release = 1 }});
    {
        var result = try history_cmd.handleHistory(&ctx, &args);
        defer result.payload.?.deinit(testing.allocator);
        try testing.expect(result.payload.?.history.single_root);
        var capture = CaptureEmitter.init(testing.allocator);
        defer capture.deinit();
        ctx.setEmitter(&capture.emitter);
        payload.renderHuman(&ctx, .generation, &result.payload.?);
        try testing.expectEqualStrings("Profile 'dev' has no history yet: it is in the single-root layout, and its next change starts one", capture.lines.items[0]);
    }

    // A generation left beside the real root/: root/ is still what is
    // active, so the generation is listed as not active, and why.
    try writeHistoryGeneration(&ctx, profile_dir, 1, 1700000000, null, &.{.{ .name = "zlib", .version = "1.3.1", .release = 1 }});
    {
        var result = try history_cmd.handleHistory(&ctx, &args);
        defer result.payload.?.deinit(testing.allocator);
        const history = result.payload.?.history;
        try testing.expect(history.single_root);
        try testing.expectEqual(@as(usize, 1), history.entries.len);
        try testing.expect(!history.entries[0].current);
        var capture = CaptureEmitter.init(testing.allocator);
        defer capture.deinit();
        ctx.setEmitter(&capture.emitter);
        payload.renderHuman(&ctx, .generation, &result.payload.?);
        try testing.expectEqualStrings("History of profile 'dev':", capture.lines.items[0]);
        try testing.expectEqualStrings("  no generation is active: the profile is in the single-root layout, and its next change converts it", capture.lines.items[1]);
    }

    // Generational, with `current` lost: listed, none active, and why.
    try tmp.dir.deleteTree(io, "mere/profiles/dev/root");
    try writeHistoryGeneration(&ctx, profile_dir, 2, 1700003600, 1, &.{});
    {
        var result = try history_cmd.handleHistory(&ctx, &args);
        defer result.payload.?.deinit(testing.allocator);
        const history = result.payload.?.history;
        try testing.expectEqualStrings("dev", history.profile);
        try testing.expect(history.problem != null);
        try testing.expectEqual(@as(usize, 2), history.entries.len);
        for (history.entries) |entry| try testing.expect(!entry.current);
        var capture = CaptureEmitter.init(testing.allocator);
        defer capture.deinit();
        ctx.setEmitter(&capture.emitter);
        payload.renderHuman(&ctx, .generation, &result.payload.?);
        try testing.expectEqualStrings("History of profile 'dev':", capture.lines.items[0]);
        try testing.expectEqualStrings("  no generation is active: it has generations but no 'current'", capture.lines.items[1]);
        try testing.expectEqualStrings("  gen-2  2023-11-14 23:13 UTC  -zlib 1.3.1-1", capture.lines.items[3]);
    }

    // A name that would leave the profiles directory is refused.
    try args.flags.put("profile", .{ .string = ".." });
    const refused = try history_cmd.handleHistory(&ctx, &args);
    defer freeResult(refused);
    try testing.expect(!refused.success);
    try testing.expect(refused.payload == null);
    try testing.expectEqual(mere.errors.Code.invalid_input, refused.failure.?.code);
}

test "generation keep, unkeep and delete -p act on the named profile's own directory" {
    const testing = std.testing;
    const io = mere.path.currentIo();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &path_buf);
    var ctx = mere.Context.init(testing.allocator, path_buf[0..root_len]);
    defer ctx.deinit();
    try tmp.dir.createDirPath(io, "mere/store");

    for ([_][]const u8{ "dev", "system" }) |name| {
        for ([_]u32{ 1, 2 }) |number| {
            const gen_path = try std.fmt.allocPrint(testing.allocator, "{s}/mere/profiles/{s}/gen-{d}", .{ ctx.root_path, name, number });
            defer testing.allocator.free(gen_path);
            try writeProfileManifest(&ctx, gen_path, number, &.{.{ .name = "zlib", .version = "1.3.1", .release = 1 }});
        }
        const current = try std.fmt.allocPrint(testing.allocator, "mere/profiles/{s}/" ++ mere.generation.CURRENT_SYMLINK, .{name});
        defer testing.allocator.free(current);
        try tmp.dir.symLink(io, "gen-2", current, .{});
    }

    var args = try makeArgs(&.{"1"});
    defer args.deinit();
    try args.flags.put("profile", .{ .string = "dev" });

    {
        const result = try generation_cmd.handleKeep(&ctx, &args);
        defer freeResult(result);
        try testing.expect(result.success);
        try tmp.dir.access(io, "mere/profiles/dev/gen-1/" ++ mere.gcroots.KEEP_MARKER, .{});
    }
    {
        const result = try generation_cmd.handleUnkeep(&ctx, &args);
        defer freeResult(result);
        try testing.expect(result.success);
        try testing.expectError(error.FileNotFound, tmp.dir.access(io, "mere/profiles/dev/gen-1/" ++ mere.gcroots.KEEP_MARKER, .{}));
    }
    {
        args.positional[0] = "2";
        const result = try generation_cmd.handleDelete(&ctx, &args);
        defer freeResult(result);
        try testing.expect(!result.success);
        try tmp.dir.access(io, "mere/profiles/dev/gen-2", .{});
    }
    {
        args.positional[0] = "1";
        const result = try generation_cmd.handleDelete(&ctx, &args);
        defer freeResult(result);
        try testing.expect(result.success);
        try testing.expectError(error.FileNotFound, tmp.dir.access(io, "mere/profiles/dev/gen-1", .{}));
    }
    // A named profile takes no GC roots.
    try testing.expectError(error.FileNotFound, tmp.dir.access(io, "mere/gc-roots", .{}));

    // A missing profile is not found, and not created.
    try args.flags.put("profile", .{ .string = "absent" });
    {
        const result = try generation_cmd.handleDelete(&ctx, &args);
        defer freeResult(result);
        try testing.expect(!result.success);
        try testing.expectEqual(@as(u8, 6), result.exit_code);
        try testing.expectError(error.FileNotFound, tmp.dir.access(io, "mere/profiles/absent", .{}));
    }

    // -p system is the system profile, whose kept generations are rooted.
    try args.flags.put("profile", .{ .string = "system" });
    const result = try generation_cmd.handleKeep(&ctx, &args);
    defer freeResult(result);
    try testing.expect(result.success);
    try tmp.dir.access(io, "mere/profiles/system/gen-1/" ++ mere.gcroots.KEEP_MARKER, .{});
    var link_buf: [std.fs.max_path_bytes]u8 = undefined;
    _ = try tmp.dir.readLink(io, "mere/gc-roots/profiles/system/kept/gen-1", &link_buf);
}

test "generation activate -p switches only the named profile's current" {
    const testing = std.testing;
    const io = mere.path.currentIo();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &path_buf);
    var ctx = mere.Context.init(testing.allocator, path_buf[0..root_len]);
    defer ctx.deinit();
    try tmp.dir.createDirPath(io, "mere/store");

    for ([_][]const u8{ "dev", "system" }) |name| {
        for ([_]u32{ 1, 2 }) |number| {
            const gen_path = try std.fmt.allocPrint(testing.allocator, "{s}/mere/profiles/{s}/gen-{d}", .{ ctx.root_path, name, number });
            defer testing.allocator.free(gen_path);
            try writeProfileManifest(&ctx, gen_path, number, &.{.{ .name = "zlib", .version = "1.3.1", .release = 1 }});
        }
        const current = try std.fmt.allocPrint(testing.allocator, "mere/profiles/{s}/" ++ mere.generation.CURRENT_SYMLINK, .{name});
        defer testing.allocator.free(current);
        try tmp.dir.symLink(io, "gen-2", current, .{});
    }

    var args = try makeArgs(&.{"1"});
    defer args.deinit();
    try args.flags.put("profile", .{ .string = "dev" });
    var link_buf: [std.fs.max_path_bytes]u8 = undefined;

    // gen-1's object is not in the store: refused, nothing switched.
    {
        const result = try generation_cmd.handleActivate(&ctx, &args);
        defer freeResult(result);
        try testing.expect(!result.success);
        const len = try tmp.dir.readLink(io, "mere/profiles/dev/" ++ mere.generation.CURRENT_SYMLINK, &link_buf);
        try testing.expectEqualStrings("gen-2", link_buf[0..len]);
    }

    try tmp.dir.createDirPath(io, "mere/store/" ++ repeat("a", 64) ++ "-zlib-1.3.1");
    // With --verify-store the object's content must match: an empty
    // directory does not.
    {
        try args.flags.put("verify-store", .{ .bool = true });
        defer _ = args.flags.remove("verify-store");
        const result = try generation_cmd.handleActivate(&ctx, &args);
        defer freeResult(result);
        try testing.expect(!result.success);
        try testing.expectEqual(@as(u8, 4), result.exit_code);
        const len = try tmp.dir.readLink(io, "mere/profiles/dev/" ++ mere.generation.CURRENT_SYMLINK, &link_buf);
        try testing.expectEqualStrings("gen-2", link_buf[0..len]);
    }
    {
        const result = try generation_cmd.handleActivate(&ctx, &args);
        defer freeResult(result);
        try testing.expect(result.success);
        try testing.expectEqualStrings("activated", result.segments.?[1].text);
        const len = try tmp.dir.readLink(io, "mere/profiles/dev/" ++ mere.generation.CURRENT_SYMLINK, &link_buf);
        try testing.expectEqualStrings("gen-1", link_buf[0..len]);
    }
    {
        const result = try generation_cmd.handleActivate(&ctx, &args);
        defer freeResult(result);
        try testing.expect(result.success);
        try testing.expectEqualStrings("already active", result.segments.?[1].text);
    }

    // The system profile was not touched, and a named profile takes no GC
    // roots.
    const len = try tmp.dir.readLink(io, "mere/profiles/system/" ++ mere.generation.CURRENT_SYMLINK, &link_buf);
    try testing.expectEqualStrings("gen-2", link_buf[0..len]);
    try testing.expectError(error.FileNotFound, tmp.dir.access(io, "mere/gc-roots", .{}));
}

fn expectCurrent(dir: std.Io.Dir, link: []const u8, want: []const u8) !void {
    var link_buf: [std.fs.max_path_bytes]u8 = undefined;
    const len = try dir.readLink(mere.path.currentIo(), link, &link_buf);
    try std.testing.expectEqualStrings(want, link_buf[0..len]);
}

test "rollback returns to the generation the active one was made from" {
    const testing = std.testing;
    const io = mere.path.currentIo();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &path_buf);
    const root = path_buf[0..root_len];
    var ctx = mere.Context.init(testing.allocator, root);
    defer ctx.deinit();
    var quiet = CaptureEmitter.init(testing.allocator);
    defer quiet.deinit();
    ctx.setEmitter(&quiet.emitter);
    try tmp.dir.createDirPath(io, "mere/store");

    // gen-2 was made from gen-1; then gen-1 was activated again and gen-3
    // made from it. Undoing gen-3 returns to gen-1, not to gen-2.
    const profile_dir = try std.fs.path.join(testing.allocator, &.{ root, "mere", "profiles", "dev" });
    defer testing.allocator.free(profile_dir);
    try writeHistoryGeneration(&ctx, profile_dir, 1, 1700000000, null, &.{
        .{ .name = "zlib", .version = "1.3.1", .release = 1 },
        .{ .name = "busybox", .version = "1.36", .release = 1 },
    });
    try writeHistoryGeneration(&ctx, profile_dir, 2, 1700003600, 1, &.{
        .{ .name = "zlib", .version = "1.3.1", .release = 2 },
        .{ .name = "busybox", .version = "1.36", .release = 1 },
        .{ .name = "jq", .version = "1.7", .release = 1 },
    });
    try writeHistoryGeneration(&ctx, profile_dir, 3, 1700090000, 1, &.{
        .{ .name = "zlib", .version = "1.3.1", .release = 1, .hash = 'b' },
    });
    const current_link = "mere/profiles/dev/" ++ mere.generation.CURRENT_SYMLINK;
    try tmp.dir.symLink(io, "gen-3", current_link, .{});

    var args = try makeArgs(&.{});
    defer args.deinit();
    try args.flags.put("profile", .{ .string = "dev" });

    // A preview names the target and the changes, and switches nothing,
    // though gen-1's objects are not in the store.
    {
        try args.flags.put("dry-run", .{ .bool = true });
        defer _ = args.flags.remove("dry-run");
        var result = try rollback_cmd.handleRollback(&ctx, &args);
        defer result.payload.?.deinit(testing.allocator);
        try testing.expect(result.success);
        const plan = result.payload.?.rollback;
        try testing.expect(plan.dry_run);
        try testing.expectEqual(@as(u32, 3), plan.from);
        try testing.expectEqual(@as(u32, 1), plan.to);
        try expectCurrent(tmp.dir, current_link, "gen-3");

        var capture = CaptureEmitter.init(testing.allocator);
        defer capture.deinit();
        ctx.setEmitter(&capture.emitter);
        defer ctx.setEmitter(&quiet.emitter);
        payload.renderHuman(&ctx, .generation, &result.payload.?);
        const expected = [_][]const u8{
            "Would roll back profile 'dev' from gen-3 to gen-1:",
            "  +busybox 1.36-1",
            "  ~zlib 1.3.1-1 (rebuilt)",
        };
        try testing.expectEqual(expected.len, capture.result_lines);
        for (expected, capture.lines.items[0..expected.len]) |want, got| try testing.expectEqualStrings(want, got);
    }

    // gen-1's objects are missing: refused, nothing switched.
    {
        const result = try rollback_cmd.handleRollback(&ctx, &args);
        defer freeResult(result);
        try testing.expect(!result.success);
        try testing.expect(result.payload == null);
        try expectCurrent(tmp.dir, current_link, "gen-3");
    }

    try tmp.dir.createDirPath(io, "mere/store/" ++ repeat("a", 64) ++ "-zlib-1.3.1");
    try tmp.dir.createDirPath(io, "mere/store/" ++ repeat("a", 64) ++ "-busybox-1.36");
    {
        var result = try rollback_cmd.handleRollback(&ctx, &args);
        defer result.payload.?.deinit(testing.allocator);
        try testing.expect(result.success);
        const plan = result.payload.?.rollback;
        try testing.expect(!plan.dry_run);
        try testing.expectEqual(@as(?mere.rollback.Plan.System, null), plan.system);
        try testing.expectEqual(@as(usize, 2), plan.changes.?.len);
        try expectCurrent(tmp.dir, current_link, "gen-1");
    }

    // gen-1 was made from nothing: there is nothing earlier to return to.
    {
        const result = try rollback_cmd.handleRollback(&ctx, &args);
        defer freeResult(result);
        try testing.expect(!result.success);
        try testing.expectEqual(@as(u8, 6), result.exit_code);
        try expectCurrent(tmp.dir, current_link, "gen-1");
    }

    // A generation that does not exist is refused; so are one whose
    // manifest cannot be read and one that is not a number.
    try tmp.dir.createDirPath(io, "mere/profiles/dev/gen-4");
    try tmp.dir.writeFile(io, .{ .sub_path = "mere/profiles/dev/gen-4/" ++ mere.generation.MANIFEST_FILENAME, .data = "not a manifest {" });
    for ([_][]const u8{ "9", "4", "gen-2" }) |requested| {
        var named = try makeArgs(&.{requested});
        defer named.deinit();
        try named.flags.put("profile", .{ .string = "dev" });
        const result = try rollback_cmd.handleRollback(&ctx, &named);
        defer freeResult(result);
        try testing.expect(!result.success);
        try testing.expectEqual(@as(u8, 2), result.exit_code);
        try expectCurrent(tmp.dir, current_link, "gen-1");
    }

    // Naming the active generation changes nothing.
    {
        var named = try makeArgs(&.{"1"});
        defer named.deinit();
        try named.flags.put("profile", .{ .string = "dev" });
        var result = try rollback_cmd.handleRollback(&ctx, &named);
        defer result.payload.?.deinit(testing.allocator);
        try testing.expect(result.success);
        var capture = CaptureEmitter.init(testing.allocator);
        defer capture.deinit();
        ctx.setEmitter(&capture.emitter);
        defer ctx.setEmitter(&quiet.emitter);
        payload.renderHuman(&ctx, .generation, &result.payload.?);
        try testing.expectEqualStrings("Profile 'dev' is already at gen-1", capture.lines.items[0]);
    }

    // A named generation, through the CLI with --json.
    try tmp.dir.createDirPath(io, "mere/store/" ++ repeat("a", 64) ++ "-jq-1.7");
    var run = try runJsonAt(root, &.{ "mere", "--json", "rollback", "-p", "dev", "2" }, rollback_cmd.meta, rollback_cmd.handleRollback);
    defer run.deinit();
    try testing.expectEqual(@as(u8, 0), run.exit);
    try expectCurrent(tmp.dir, current_link, "gen-2");
    const view = run.get("result").object;
    try testing.expectEqualStrings("dev", view.get("profile").?.string);
    try testing.expectEqual(@as(i64, 1), view.get("from").?.integer);
    try testing.expectEqual(@as(i64, 2), view.get("to").?.integer);
    try testing.expect(!view.get("dry_run").?.bool);
    try testing.expect(view.get("system").? == .null);
    const changes = view.get("changes").?.array.items;
    try testing.expectEqual(@as(usize, 2), changes.len);
    try testing.expectEqualStrings("jq", changes[0].object.get("package").?.string);
    try testing.expectEqualStrings("added", changes[0].object.get("kind").?.string);
    try testing.expectEqualStrings("zlib", changes[1].object.get("package").?.string);
    try testing.expectEqualStrings("changed", changes[1].object.get("kind").?.string);
}

test "rollback leaves an active generation whose manifest cannot be read" {
    const testing = std.testing;
    const io = mere.path.currentIo();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &path_buf);
    const root = path_buf[0..root_len];
    var ctx = mere.Context.init(testing.allocator, root);
    defer ctx.deinit();
    var quiet = CaptureEmitter.init(testing.allocator);
    defer quiet.deinit();
    ctx.setEmitter(&quiet.emitter);
    try tmp.dir.createDirPath(io, "mere/store/" ++ repeat("a", 64) ++ "-zlib-1.3.1");

    const profile_dir = try std.fs.path.join(testing.allocator, &.{ root, "mere", "profiles", "dev" });
    defer testing.allocator.free(profile_dir);
    try writeHistoryGeneration(&ctx, profile_dir, 1, 1700000000, null, &.{.{ .name = "zlib", .version = "1.3.1", .release = 1 }});
    try writeHistoryGeneration(&ctx, profile_dir, 2, 1700003600, 1, &.{.{ .name = "zlib", .version = "1.3.1", .release = 1 }});
    try tmp.dir.createDirPath(io, "mere/profiles/dev/gen-3");
    try tmp.dir.writeFile(io, .{ .sub_path = "mere/profiles/dev/gen-3/" ++ mere.generation.MANIFEST_FILENAME, .data = "not a manifest {" });
    const current_link = "mere/profiles/dev/" ++ mere.generation.CURRENT_SYMLINK;
    try tmp.dir.symLink(io, "gen-3", current_link, .{});

    var args = try makeArgs(&.{});
    defer args.deinit();
    try args.flags.put("profile", .{ .string = "dev" });
    try args.flags.put("dry-run", .{ .bool = true });
    {
        var result = try rollback_cmd.handleRollback(&ctx, &args);
        defer result.payload.?.deinit(testing.allocator);
        try testing.expect(result.success);
        const plan = result.payload.?.rollback;
        try testing.expectEqual(@as(u32, 3), plan.from);
        try testing.expectEqual(@as(u32, 2), plan.to);
        try testing.expect(plan.changes == null);

        var capture = CaptureEmitter.init(testing.allocator);
        defer capture.deinit();
        ctx.setEmitter(&capture.emitter);
        defer ctx.setEmitter(&quiet.emitter);
        payload.renderHuman(&ctx, .generation, &result.payload.?);
        try testing.expectEqual(@as(usize, 1), capture.result_lines);
        try testing.expectEqualStrings("Would roll back profile 'dev' from gen-3 to gen-2 (gen-3's manifest could not be read, so its changes are unknown)", capture.lines.items[0]);
    }

    var run = try runJsonAt(root, &.{ "mere", "--json", "rollback", "-p", "dev" }, rollback_cmd.meta, rollback_cmd.handleRollback);
    defer run.deinit();
    try testing.expectEqual(@as(u8, 0), run.exit);
    try expectCurrent(tmp.dir, current_link, "gen-2");
    const view = run.get("result").object;
    try testing.expectEqual(@as(i64, 2), view.get("to").?.integer);
    try testing.expect(view.get("changes").? == .null);

    // Already at gen-2: nothing to do, and not reported as a dry run.
    var again = try runJsonAt(root, &.{ "mere", "--json", "rollback", "-p", "dev", "2" }, rollback_cmd.meta, rollback_cmd.handleRollback);
    defer again.deinit();
    try testing.expectEqual(@as(u8, 0), again.exit);
    const same = again.get("result").object;
    try testing.expectEqual(@as(i64, 2), same.get("from").?.integer);
    try testing.expect(!same.get("dry_run").?.bool);
}

test "rollback of a profile with no active generation is refused" {
    const testing = std.testing;
    const io = mere.path.currentIo();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &path_buf);
    var ctx = mere.Context.init(testing.allocator, path_buf[0..root_len]);
    defer ctx.deinit();
    try tmp.dir.createDirPath(io, "mere/store");

    var args = try makeArgs(&.{});
    defer args.deinit();
    try args.flags.put("dry-run", .{ .bool = true });

    // No system profile yet.
    {
        const result = try rollback_cmd.handleRollback(&ctx, &args);
        defer freeResult(result);
        try testing.expect(!result.success);
        try testing.expectEqual(@as(u8, 6), result.exit_code);
    }
    // Generations, but none active.
    const profile_dir = try std.fs.path.join(testing.allocator, &.{ ctx.root_path, "mere", "profiles", "system" });
    defer testing.allocator.free(profile_dir);
    try writeHistoryGeneration(&ctx, profile_dir, 1, 1700000000, null, &.{});
    try writeHistoryGeneration(&ctx, profile_dir, 2, 1700003600, 1, &.{});
    {
        const result = try rollback_cmd.handleRollback(&ctx, &args);
        defer freeResult(result);
        try testing.expect(!result.success);
        try testing.expectEqual(@as(u8, 6), result.exit_code);
    }
    // A named profile that does not exist.
    try args.flags.put("profile", .{ .string = "absent" });
    const result = try rollback_cmd.handleRollback(&ctx, &args);
    defer freeResult(result);
    try testing.expect(!result.success);
    try testing.expectEqual(@as(u8, 6), result.exit_code);
    try testing.expectError(error.FileNotFound, tmp.dir.access(io, "mere/profiles/absent", .{}));
}

test "search returns matching packages as a payload and renders one line each" {
    const testing = std.testing;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(mere.path.currentIo(), &path_buf);
    var ctx = mere.Context.init(testing.allocator, path_buf[0..root_len]);
    defer ctx.deinit();
    defer mere.install.test_support.releaseRoot(&ctx);
    ctx.home_dir = ctx.root_path;

    var repo = try mere.install.test_support.Repo.init(&ctx);
    defer repo.deinit();
    try repo.addPackage("zlib", "1.3.1", &.{});
    try repo.addPackage("zlib-dev", "1.3.1", &.{});
    try repo.addPackage("other", "1.0.0", &.{});
    try repo.publish();

    var capture = CaptureEmitter.init(testing.allocator);
    defer capture.deinit();
    ctx.custom_emitter = &capture.emitter;
    defer ctx.custom_emitter = null;

    var args = try makeArgs(&.{"zlib"});
    defer args.deinit();
    const result = try search_cmd.handleSearch(&ctx, &args);
    try testing.expect(result.message == null);
    var data = result.payload.?;
    defer data.deinit(testing.allocator);
    const hits = data.search_hits;
    try testing.expectEqual(@as(usize, 2), hits.len);
    for (hits) |hit| {
        try testing.expect(std.mem.startsWith(u8, hit.name, "zlib"));
        try testing.expectEqualStrings("1.3.1", hit.version);
    }

    capture.clear();
    payload.renderHuman(&ctx, .search, &data);
    try testing.expectEqual(@as(usize, 2), capture.result_lines);
    try testing.expect(capture.contains(" / zlib 1.3.1-"));
    try testing.expect(capture.contains(" / zlib-dev 1.3.1-"));

    // No match is a failure with a message, not an empty payload.
    var none_args = try makeArgs(&.{"nothing-matches"});
    defer none_args.deinit();
    const none = try search_cmd.handleSearch(&ctx, &none_args);
    defer freeResult(none);
    try testing.expect(!none.success);
    try testing.expect(none.payload == null);
}

test "profile list frees the profiles it collected when a later one fails" {
    const testing = std.testing;
    const io = mere.path.currentIo();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &path_buf);
    var ctx = mere.Context.init(testing.allocator, path_buf[0..root_len]);
    defer ctx.deinit();

    var args = types.ParsedArgs.init(testing.allocator);
    defer args.deinit();

    for ([_][]const u8{ "p0", "p1", "p2", "p3" }) |name| {
        var buf: [64]u8 = undefined;
        try tmp.dir.createDirPath(io, try std.mem.print(&buf, "mere/profiles/{s}/root", .{name}));
    }

    // A broken named profile is listed, so break the system profile: its
    // `current` names no generation. Profiles are read in name order, so
    // the named ones have been collected when it fails.
    try tmp.dir.createDirPath(io, "mere/profiles/system");
    try tmp.dir.symLink(io, "elsewhere", "mere/profiles/system/current", .{});

    const result = try profile_cmd.handleList(&ctx, &args);
    defer freeResult(result);
    try testing.expect(!result.success);
    try testing.expect(result.payload == null);
}

test "search hits render as one full line, marking local repositories" {
    const testing = std.testing;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(mere.path.currentIo(), &path_buf);
    var ctx = mere.Context.init(testing.allocator, path_buf[0..root_len]);
    defer ctx.deinit();

    var hits = [_]payload.SearchHit{
        .{ .repo_name = "mere", .is_local = false, .name = "zlib", .version = "1.3.1", .release = 2, .arch = "x86_64" },
        .{ .repo_name = "dev", .is_local = true, .name = "zlib-dev", .version = "1.3.1", .release = 10, .arch = "aarch64" },
    };
    const data: payload.Payload = .{ .search_hits = &hits };

    var capture = CaptureEmitter.init(testing.allocator);
    defer capture.deinit();
    ctx.setEmitter(&capture.emitter);
    payload.renderHuman(&ctx, .search, &data);
    try testing.expectEqual(@as(usize, 2), capture.result_lines);
    try testing.expectEqualStrings("mere / zlib 1.3.1-2 (x86_64)", capture.lines.items[0]);
    try testing.expectEqualStrings("dev [local] / zlib-dev 1.3.1-10 (aarch64)", capture.lines.items[1]);

    var view = try viewOf(&data);
    defer view.deinit();
    const listed = view.value.object.get("hits").?.array.items;
    try testing.expectEqual(@as(usize, 2), listed.len);
    const local = listed[1].object;
    try testing.expectEqualStrings("dev", local.get("repository").?.string);
    try testing.expect(local.get("local").?.bool);
    try testing.expectEqualStrings("zlib-dev", local.get("name").?.string);
    try testing.expectEqualStrings("1.3.1", local.get("version").?.string);
    try testing.expectEqual(@as(i64, 10), local.get("release").?.integer);
    try testing.expectEqualStrings("aarch64", local.get("arch").?.string);
    try testing.expect(!listed[0].object.get("local").?.bool);
}

test "a real install reports whether system activation was deferred" {
    const testing = std.testing;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(mere.path.currentIo(), &path_buf);
    var ctx = mere.Context.init(testing.allocator, path_buf[0..root_len]);
    defer ctx.deinit();
    defer mere.install.test_support.releaseRoot(&ctx);
    ctx.home_dir = ctx.root_path;

    var repo = try mere.install.test_support.Repo.init(&ctx);
    defer repo.deinit();
    try repo.addPackage("A", "1.0.0", &.{});
    try repo.publish();

    var capture = CaptureEmitter.init(testing.allocator);
    defer capture.deinit();
    ctx.custom_emitter = &capture.emitter;
    defer ctx.custom_emitter = null;

    // Without root, the system profile's change stays in the store.
    var args = try makeArgs(&.{"A"});
    defer args.deinit();
    const system = try install_cmd.handleInstall(&ctx, &args);
    defer freeResult(system);
    try testing.expect(system.success);
    const system_change = system.payload.?.change;
    try testing.expect(!system_change.dry_run);
    try testing.expectEqual(!mere.store.isPrivileged(), system_change.plans.activation_deferred);
    try testing.expect(!system_change.plans.incomplete);
    // A store-only change changes no profile, so it has no plan.
    if (system_change.plans.activation_deferred) {
        try testing.expectEqual(@as(usize, 0), system_change.plans.plans.items.len);
    } else {
        _ = try expectOnlyEntry(system_change, "A", .add);
    }

    // A named profile is always activated.
    try args.flags.put("profile", .{ .string = "work" });
    const work = try install_cmd.handleInstall(&ctx, &args);
    defer freeResult(work);
    const work_change = work.payload.?.change;
    try testing.expect(!work_change.plans.activation_deferred);
    const entry = try expectOnlyEntry(work_change, "A", .add);
    try testing.expectEqualStrings("1.0.0", entry.new.?.version);

    var view = try viewOf(&work.payload.?);
    defer view.deinit();
    const doc = view.value.object;
    try testing.expectEqualStrings("work", doc.get("profile").?.string);
    try testing.expect(!doc.get("dry_run").?.bool);
    try testing.expect(!doc.get("activation_deferred").?.bool);
    try testing.expect(!doc.get("incomplete").?.bool);
    try testing.expect(doc.get("applied_from").? == .null);
    const plans = doc.get("plans").?.array.items;
    try testing.expectEqual(@as(usize, 1), plans.len);
    try testing.expectEqualStrings("work", plans[0].object.get("profile").?.string);
    const entries = plans[0].object.get("entries").?.array.items;
    try testing.expectEqual(@as(usize, 1), entries.len);
    const added = entries[0].object;
    try testing.expectEqualStrings("A", added.get("name").?.string);
    try testing.expectEqualStrings("add", added.get("change").?.string);
    try testing.expect(added.get("old").? == .null);
    try testing.expect(added.get("requested").?.bool);
    try testing.expectEqual(@as(usize, 0), added.get("needed_by").?.array.items.len);
    const new = added.get("new").?.object;
    try testing.expectEqualStrings("1.0.0", new.get("version").?.string);
    try testing.expectEqualStrings(entry.new.?.content_hash, new.get("content_hash").?.string);
}

test "explain gives one code in full, with a fix naming the root" {
    const testing = std.testing;
    var ctx = mere.Context.init(testing.allocator, "/r");
    defer ctx.deinit();
    var args = try makeArgs(&.{"root_not_initialized"});
    defer args.deinit();
    const result = try explain_cmd.handleExplain(&ctx, &args);
    try testing.expect(result.success);
    var data = result.payload.?;
    defer data.deinit(testing.allocator);
    try testing.expect(!data.explanation.all);
    try testing.expectEqual(@as(usize, 1), data.explanation.entries.len);
    try testing.expectEqual(mere.errors.Code.root_not_initialized, data.explanation.entries[0].code);
    try testing.expectEqualStrings("mere --root /r store init", data.explanation.entries[0].fix.?);

    var capture = CaptureEmitter.init(testing.allocator);
    defer capture.deinit();
    ctx.setEmitter(&capture.emitter);
    payload.renderHuman(&ctx, null, &data);
    const code = mere.errors.Code.root_not_initialized;
    const expected = [_][]const u8{
        "root_not_initialized: " ++ comptime code.meaning(),
        "  exit status 6 (not_ready): " ++ comptime mere.errors.ExitClass.not_ready.meaning(),
        "  " ++ comptime code.detail(),
        "  fix: mere --root /r store init",
    };
    try testing.expectEqual(expected.len, capture.result_lines);
    for (expected, capture.lines.items[0..expected.len]) |want, got| try testing.expectEqualStrings(want, got);
}

test "explain with no code lists every code, and --json gives each in full" {
    const testing = std.testing;
    const codes = std.enums.values(mere.errors.Code);
    {
        var ctx = mere.Context.init(testing.allocator, "/");
        defer ctx.deinit();
        var args = types.ParsedArgs.init(testing.allocator);
        defer args.deinit();
        const result = try explain_cmd.handleExplain(&ctx, &args);
        var data = result.payload.?;
        defer data.deinit(testing.allocator);
        try testing.expect(data.explanation.all);
        try testing.expectEqual(codes.len, data.explanation.entries.len);
        for (codes, data.explanation.entries) |code, entry| try testing.expectEqual(code, entry.code);

        var capture = CaptureEmitter.init(testing.allocator);
        defer capture.deinit();
        ctx.setEmitter(&capture.emitter);
        payload.renderHuman(&ctx, null, &data);
        try testing.expectEqual(codes.len, capture.result_lines);
        try testing.expectEqualStrings("store_locked              5  " ++ comptime mere.errors.Code.store_locked.meaning(), capture.lines.items[@backingInt(mere.errors.Code.store_locked)]);
    }

    var run = try runJsonAt("/", &.{ "mere", "--json", "explain" }, explain_cmd.meta, explain_cmd.handleExplain);
    defer run.deinit();
    try testing.expectEqual(@as(u8, 0), run.exit);
    const listed = run.get("result").object.get("codes").?.array.items;
    try testing.expectEqual(codes.len, listed.len);
    const locked = listed[@backingInt(mere.errors.Code.store_locked)].object;
    try testing.expectEqualStrings("store_locked", locked.get("code").?.string);
    try testing.expectEqualStrings("transient", locked.get("class").?.string);
    try testing.expectEqual(@as(i64, 5), locked.get("exit_status").?.integer);
    try testing.expectEqualStrings(mere.errors.Code.store_locked.detail(), locked.get("detail").?.string);
    try testing.expect(locked.get("fix").? != .null);
    try testing.expect(listed[@backingInt(mere.errors.Code.failed)].object.get("fix").? == .null);
}

test "explain refuses an unknown code and suggests the nearest, naming the root" {
    const testing = std.testing;
    for ([_]struct { root: []const u8, code: []const u8, hint: []const u8 }{
        .{ .root = "/", .code = "store_lock", .hint = "mere explain store_locked" },
        .{ .root = "/r", .code = "store_lock", .hint = "mere --root /r explain store_locked" },
        .{ .root = "/r", .code = "zzzzzzzzzzzz", .hint = "mere --root /r explain (lists every code)" },
    }) |case| {
        var ctx = mere.Context.init(testing.allocator, case.root);
        defer ctx.deinit();
        var args = try makeArgs(&.{case.code});
        defer args.deinit();
        try testing.expectError(error.InvalidInput, explain_cmd.handleExplain(&ctx, &args));
        try mere.errors.expectExplained(&ctx, error.InvalidInput, .{ .subject = case.code });
        try testing.expectEqualStrings(case.hint, ctx.getDiagnosticContext().hint.?);
    }
}

test "explain refuses more than one code" {
    const testing = std.testing;
    var ctx = mere.Context.init(testing.allocator, "/");
    defer ctx.deinit();
    var args = try makeArgs(&.{ "network", "integrity" });
    defer args.deinit();
    try testing.expectError(error.InvalidInput, explain_cmd.handleExplain(&ctx, &args));
    try mere.errors.expectExplained(&ctx, error.InvalidInput, .{ .subject = "integrity" });
}

test "doctor on an uninitialized root fails with its report as the result" {
    const testing = std.testing;
    const root = "/nonexistent-mere-doctor-root";
    var run = try runJsonAt(root, &.{ "mere", "--json", "doctor" }, doctor_cmd.meta, doctor_cmd.handleDoctor);
    defer run.deinit();
    try testing.expectEqual(@as(u8, 1), run.exit);
    try testing.expect(run.error_line);
    try testing.expectEqualStrings("failed", run.get("error").object.get("code").?.string);
    const view = run.get("result").object;
    try testing.expectEqual(@as(i64, 1), view.get("problems").?.integer);
    const checks = view.get("checks").?.array.items;
    const first = checks[0].object;
    try testing.expectEqualStrings("root", first.get("kind").?.string);
    try testing.expectEqualStrings("problem", first.get("status").?.string);
    try testing.expect(first.get("subject").? == .null);
    try testing.expectEqualStrings("mere --root " ++ root ++ " store init", first.get("fix").?.string);
    try testing.expectEqualStrings("namespaces", checks[checks.len - 1].object.get("kind").?.string);
}

test "doctor writes one line per check, fixes under them, and a count" {
    const testing = std.testing;
    var ctx = mere.Context.init(testing.allocator, "/test");
    defer ctx.deinit();
    const report = try testing.allocator.create(mere.doctor.Report);
    report.* = .{ .arena = .init(testing.allocator), .checks = &.{
        .{ .kind = .root, .status = .ok, .summary = "/test is initialized" },
        .{ .kind = .repository, .subject = "main", .status = .problem, .summary = "it has no record of a sync and no metadata that verifies", .fix = "mere --root /test sync" },
        .{ .kind = .namespaces, .status = .warning, .summary = "overlayfs is not available" },
    } };
    // Made by hand, so freed by hand: the arena holds nothing.
    defer {
        report.arena.deinit();
        testing.allocator.destroy(report);
    }
    const data: payload.Payload = .{ .doctor = report };

    var capture = CaptureEmitter.init(testing.allocator);
    defer capture.deinit();
    ctx.setEmitter(&capture.emitter);
    payload.renderHuman(&ctx, null, &data);
    const expected = [_][]const u8{
        "ok       root: /test is initialized",
        "problem  repository main: it has no record of a sync and no metadata that verifies",
        "         fix: mere --root /test sync",
        "warning  namespaces: overlayfs is not available",
        "1 problem, 1 warning",
    };
    try testing.expectEqual(expected.len, capture.result_lines);
    for (expected, capture.lines.items[0..expected.len]) |want, got| try testing.expectEqualStrings(want, got);

    const result = doctor_cmd.finish(report);
    try testing.expect(!result.success);
    try testing.expectEqual(@as(u8, 1), result.exit_code);
}

test "doctor with warnings and no problems succeeds, its report the result" {
    const testing = std.testing;
    const report = try testing.allocator.create(mere.doctor.Report);
    report.* = .{ .arena = .init(testing.allocator), .checks = &.{
        .{ .kind = .root, .status = .ok, .summary = "/test is initialized" },
        .{ .kind = .namespaces, .status = .warning, .summary = "overlayfs is not available" },
    } };
    defer {
        report.arena.deinit();
        testing.allocator.destroy(report);
    }
    const result = doctor_cmd.finish(report);
    try testing.expect(result.success);
    try testing.expectEqual(@as(u8, 0), result.exit_code);
    try testing.expect(result.failure == null);
    try testing.expect(result.payload.?.doctor == report);
}

// Every file below src/cli with tests, for the reason src/all_tests.zig gives.
test {
    _ = @import("topics.zig");
    _ = @import("orientation.zig");
    _ = @import("cli.zig");
    _ = @import("sync_options.zig");
    _ = @import("commands/shell.zig");
}

/// The real command tree, with help, results and log lines captured.
const HelpHarness = struct {
    arena: std.heap.ArenaAllocator,
    cli: cli_mod.CLI,
    root: command.Command,
    ctx: mere.Context,
    capture: CaptureEmitter,
    help: std.Io.Writer.Allocating,
    out: std.Io.Writer.Allocating,

    /// Set up in place: the CLI and the context keep pointers into it.
    fn init(self: *HelpHarness) !void {
        const testing = std.testing;
        self.arena = .init(testing.allocator);
        const a = self.arena.allocator();
        self.cli = cli_mod.CLI.init(a, "mere", &main_mod.global_flags);
        self.root = command.Command.init(a, .{ .name = "mere", .description = "root" }, unreachableHandler);
        try main_mod.registerCommands(a, &self.cli, &self.root);
        self.cli.setRootCommand(&self.root);
        self.ctx = mere.Context.init(testing.allocator, "/test");
        self.capture = CaptureEmitter.init(testing.allocator);
        self.ctx.setEmitter(&self.capture.emitter);
        self.help = .init(testing.allocator);
        self.out = .init(testing.allocator);
        self.cli.help_out = &self.help.writer;
        self.cli.result_out = &self.out.writer;
    }

    fn deinit(self: *HelpHarness) void {
        self.out.deinit();
        self.help.deinit();
        self.capture.deinit();
        self.ctx.deinit();
        self.arena.deinit();
    }

    fn run(self: *HelpHarness, argv: []const []const u8) u8 {
        self.help.clearRetainingCapacity();
        self.out.clearRetainingCapacity();
        self.capture.clear();
        return self.cli.execute(argv, &self.ctx);
    }
};

test "every command a help topic names is one execute accepts" {
    const testing = std.testing;
    var h: HelpHarness = undefined;
    try h.init();
    defer h.deinit();

    var count: usize = 0;
    for (topics.all) |topic| {
        var commands = topics.commandsIn(topic.text);
        while (commands.next()) |text| {
            count += 1;
            errdefer std.debug.print("in help topic '{s}': {s}\n", .{ topic.name, text });
            var words: std.ArrayList([]const u8) = .empty;
            defer words.deinit(testing.allocator);
            var it = std.mem.tokenizeScalar(u8, text, ' ');
            while (it.next()) |word| try words.append(testing.allocator, word);
            _ = try h.cli.check(words.items);
        }
    }
    try testing.expect(count >= 20);
}

test "every command bare mere suggests is one execute accepts" {
    const testing = std.testing;
    var h: HelpHarness = undefined;
    try h.init();
    defer h.deinit();

    for ([_][]const orientation_view.Suggestion{ &orientation_view.suggestions, &orientation_view.init_suggestions }) |list| {
        for (list) |suggestion| {
            errdefer std.debug.print("bare mere suggests: {s}\n", .{suggestion.command});
            var words: std.ArrayList([]const u8) = .empty;
            defer words.deinit(testing.allocator);
            try words.append(testing.allocator, "mere");
            var it = std.mem.tokenizeScalar(u8, suggestion.command, ' ');
            while (it.next()) |word| try words.append(testing.allocator, word);
            _ = try h.cli.check(words.items);
        }
    }
}

test "bare mere orients and exits 0; with only --json it is still a usage error" {
    const testing = std.testing;
    var h: HelpHarness = undefined;
    try h.init();
    defer h.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = path_buf[0..try tmp.dir.realPath(mere.path.currentIo(), &path_buf)];
    try h.ctx.setRoot(root);

    try testing.expectEqual(@as(u8, 0), h.run(&.{"mere"}));
    const not_initialized = try std.fmt.allocPrint(testing.allocator, "{s} is not initialized.\n", .{root});
    defer testing.allocator.free(not_initialized);
    try testing.expect(std.mem.indexOf(u8, h.out.written(), not_initialized) != null);
    try testing.expectEqual(@as(usize, 0), h.help.written().len);

    try tmp.dir.createDirPath(mere.path.currentIo(), "mere/store");
    try testing.expectEqual(@as(u8, 0), h.run(&.{ "mere", "-v" }));
    try testing.expect(std.mem.indexOf(u8, h.out.written(), "Common commands:\n") != null);
    try testing.expect(std.mem.indexOf(u8, h.out.written(), "System profile   nothing installed\n") != null);

    try testing.expectEqual(@as(u8, 2), h.run(&.{ "mere", "--json" }));
}

test "the recipe in the recipes topic is a valid recipe" {
    const testing = std.testing;
    var ctx = mere.Context.init(testing.allocator, "/test");
    defer ctx.deinit();
    var recipe = try mere.recipe.parse(&ctx, topics.minimal_recipe);
    defer recipe.deinit();
    try testing.expectEqualStrings("hello", recipe.name);
    try testing.expect(std.mem.indexOf(u8, topics.find("recipes").?.text, "    package \"hello\" {\n") != null);
}

test "mere help shows a topic, a command's help, or the list of commands" {
    const testing = std.testing;
    var h: HelpHarness = undefined;
    try h.init();
    defer h.deinit();

    // A topic is the result, written as it is.
    try testing.expectEqual(@as(u8, 0), h.run(&.{ "mere", "help", "roots" }));
    try testing.expectEqualStrings(topics.find("roots").?.text, h.out.written());
    try testing.expectEqual(@as(usize, 0), h.help.written().len);
    try testing.expectEqual(@as(u8, 0), h.run(&.{ "mere", "--root", "/r", "help", "trust" }));
    try testing.expectEqualStrings(topics.find("trust").?.text, h.out.written());

    // A command: its help, as --help gives it.
    try testing.expectEqual(@as(u8, 0), h.run(&.{ "mere", "help", "store", "generation", "list" }));
    const via_help = try testing.allocator.dupe(u8, h.help.written());
    defer testing.allocator.free(via_help);
    try testing.expect(std.mem.startsWith(u8, via_help, "Usage: mere store generation list"));
    try testing.expectEqual(@as(u8, 0), h.run(&.{ "mere", "store", "generation", "list", "--help" }));
    try testing.expectEqualStrings(h.help.written(), via_help);

    // Alone: the list of commands, which names the topics.
    try testing.expectEqual(@as(u8, 0), h.run(&.{ "mere", "help" }));
    try testing.expect(std.mem.startsWith(u8, h.help.written(), "Usage: mere <subcommand>"));
    try testing.expect(std.mem.endsWith(u8, h.help.written(), "Use 'mere help <topic>' for a guide to roots, profiles, trust or recipes.\n"));
    try testing.expect(std.mem.indexOf(u8, h.help.written(), "\n  help ") != null);

    // `help` itself, and `help` after a command, as before.
    try testing.expectEqual(@as(u8, 0), h.run(&.{ "mere", "help", "help" }));
    try testing.expect(std.mem.startsWith(u8, h.help.written(), "Usage: mere help [topic]"));
    try testing.expectEqual(@as(u8, 0), h.run(&.{ "mere", "help", "roots", "--help" }));
    try testing.expect(std.mem.startsWith(u8, h.help.written(), "Usage: mere help [topic]"));
    try testing.expectEqual(@as(u8, 0), h.run(&.{ "mere", "install", "help" }));
    try testing.expect(std.mem.startsWith(u8, h.help.written(), "Usage: mere install"));
    try testing.expectEqual(@as(usize, 0), h.out.written().len);
}

test "mere help refuses a name that is neither a topic nor a command" {
    const testing = std.testing;
    var h: HelpHarness = undefined;
    try h.init();
    defer h.deinit();

    try testing.expectEqual(@as(u8, 2), h.run(&.{ "mere", "help", "trsut" }));
    try testing.expectEqual(@as(usize, 0), h.out.written().len);
    try testing.expectEqual(@as(usize, 0), h.help.written().len);
    try testing.expect(h.capture.contains("no help topic or command is named 'trsut'; the topics are roots, profiles, trust or recipes"));
    try testing.expect(h.capture.contains("did you mean 'trust'?"));

    // Commands are suggested too.
    try testing.expectEqual(@as(u8, 2), h.run(&.{ "mere", "help", "instal" }));
    try testing.expect(h.capture.contains("did you mean 'install'?"));

    // A second word is not a topic.
    try testing.expectEqual(@as(u8, 2), h.run(&.{ "mere", "help", "roots", "trust" }));
    try testing.expect(h.capture.contains("help takes one topic"));
    try testing.expectEqual(@as(usize, 0), h.out.written().len);

    // A mistyped subcommand gets a suggestion at its level.
    try testing.expectEqual(@as(u8, 2), h.run(&.{ "mere", "help", "store", "verfy" }));
    try testing.expect(h.capture.contains("unknown command 'verfy' for 'mere store'"));
    try testing.expect(h.capture.contains("did you mean 'verify'?"));
    try testing.expectEqual(@as(usize, 0), h.help.written().len);

    // An option is the help command's to refuse.
    try testing.expectEqual(@as(u8, 2), h.run(&.{ "mere", "help", "-p" }));
    try testing.expect(h.capture.contains("unknown option '-p'"));
    try testing.expectEqual(@as(usize, 0), h.out.written().len);

    // `--` is neither a topic nor a command.
    try testing.expectEqual(@as(u8, 2), h.run(&.{ "mere", "help", "--", "roots" }));
    try testing.expect(h.capture.contains("no help topic or command is named '--'"));
    try testing.expectEqual(@as(usize, 0), h.out.written().len);
}

test "mere help under --json: a topic, every topic, and never a command's help" {
    const testing = std.testing;
    var h: HelpHarness = undefined;
    try h.init();
    defer h.deinit();

    try testing.expectEqual(@as(u8, 0), h.run(&.{ "mere", "--json", "help", "profiles" }));
    {
        var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, h.out.written(), .{});
        defer parsed.deinit();
        const doc = parsed.value.object;
        try testing.expect(doc.get("ok").?.bool);
        try testing.expectEqualStrings("help", doc.get("command").?.string);
        const listed = doc.get("result").?.object.get("topics").?.array.items;
        try testing.expectEqual(@as(usize, 1), listed.len);
        const topic = topics.find("profiles").?;
        try testing.expectEqualStrings(topic.name, listed[0].object.get("name").?.string);
        try testing.expectEqualStrings(topic.summary, listed[0].object.get("summary").?.string);
        try testing.expectEqualStrings(topic.text, listed[0].object.get("text").?.string);
    }

    try testing.expectEqual(@as(u8, 0), h.run(&.{ "mere", "--json", "help" }));
    {
        var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, h.out.written(), .{});
        defer parsed.deinit();
        const listed = parsed.value.object.get("result").?.object.get("topics").?.array.items;
        try testing.expectEqual(topics.all.len, listed.len);
        for (topics.all, listed) |topic, item| try testing.expectEqualStrings(topic.name, item.object.get("name").?.string);
    }
    try testing.expectEqual(@as(usize, 0), h.help.written().len);

    for ([_][]const []const u8{
        &.{ "mere", "--json", "help", "install" },
        &.{ "mere", "--json", "install", "--help" },
    }) |argv| {
        try testing.expectEqual(@as(u8, 2), h.run(argv));
        var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, h.out.written(), .{});
        defer parsed.deinit();
        try testing.expectEqualStrings("json_unsupported", parsed.value.object.get("error").?.object.get("code").?.string);
        try testing.expectEqual(@as(usize, 0), h.help.written().len);
    }

    try testing.expectEqual(@as(u8, 2), h.run(&.{ "mere", "--json", "help", "nonesuch" }));
    var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, h.out.written(), .{});
    defer parsed.deinit();
    try testing.expectEqualStrings("invalid_input", parsed.value.object.get("error").?.object.get("code").?.string);
}

test "help lists every topic with its summary when asked for none" {
    const testing = std.testing;
    var ctx = mere.Context.init(testing.allocator, "/test");
    defer ctx.deinit();
    var args = types.ParsedArgs.init(testing.allocator);
    defer args.deinit();
    const result = try help_cmd.handleHelp(&ctx, &args);
    var data = result.payload.?;
    defer data.deinit(testing.allocator);
    try testing.expect(data.help_topics.all);
    try testing.expect(payload.rawHuman(&data) == null);

    var capture = CaptureEmitter.init(testing.allocator);
    defer capture.deinit();
    ctx.setEmitter(&capture.emitter);
    payload.renderHuman(&ctx, null, &data);
    try testing.expectEqual(topics.all.len, capture.result_lines);
    try testing.expectEqualStrings("roots       " ++ topics.all[0].summary, capture.lines.items[0]);
}

test "output that cannot be written to stdout is an error, not a success" {
    const testing = std.testing;
    var h: HelpHarness = undefined;
    try h.init();
    defer h.deinit();
    var help_full: std.Io.Writer = .fixed(&.{});
    h.cli.help_out = &help_full;

    const requests = [_][]const []const u8{
        &.{ "mere", "--help" },
        &.{ "mere", "help" },
        &.{ "mere", "help", "store" },
        &.{ "mere", "store", "verify", "--help" },
        &.{ "mere", "--version" },
    };
    for (requests) |argv| {
        try testing.expectEqual(@as(u8, 1), h.run(argv));
        try testing.expect(h.capture.contains("cannot write to stdout"));
    }

    // A group's help is shown for a usage error, which it stays.
    try testing.expectEqual(@as(u8, 2), h.run(&.{ "mere", "store" }));
    try testing.expect(h.capture.contains("cannot write to stdout"));
    try testing.expect(h.capture.contains("missing subcommand"));
}

test "a service log that cannot be written fails mere logs" {
    const testing = std.testing;
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try testing.expect(service_cmd.writeLog(&out.writer, "started\n").success);
    try testing.expectEqualStrings("started\n", out.written());

    var buffer: [64]u8 = undefined;
    var full: FullStdout = .init(&buffer);
    // One that fits in the buffer fails in the flush, a longer one before it.
    for ([_][]const u8{ "started\n", "a log longer than the buffer " ++ "that stdout is written through, so it fails before the flush\n" }) |log| {
        const result = service_cmd.writeLog(&full.writer, log);
        try testing.expect(!result.success);
        try testing.expectEqual(@as(u8, 1), result.exit_code);
        try testing.expectEqualStrings("cannot write to stdout", result.message.?);
    }
}

/// A stdout that takes everything into its buffer and fails when flushed.
const FullStdout = struct {
    writer: std.Io.Writer,

    fn init(buffer: []u8) FullStdout {
        return .{ .writer = .{ .buffer = buffer, .vtable = &.{ .drain = drain, .flush = flush } } };
    }

    fn drain(_: *std.Io.Writer, _: []const []const u8, _: usize) std.Io.Writer.Error!usize {
        return error.WriteFailed;
    }

    fn flush(_: *std.Io.Writer) std.Io.Writer.Error!void {
        return error.WriteFailed;
    }
};

test "a result lost in the last flush fails a command that succeeded, and only that" {
    const testing = std.testing;
    const cases = [_]struct { handler: command.CommandHandler, exit: u8, reported: bool }{
        .{ .handler = answeringHandler, .exit = 1, .reported = true },
        // Its own failure is the one to report.
        .{ .handler = silentFailure, .exit = 1, .reported = false },
    };
    for (cases) |case| {
        var ctx = mere.Context.init(testing.allocator, "/test");
        defer ctx.deinit();
        var capture = CaptureEmitter.init(testing.allocator);
        defer capture.deinit();
        ctx.setEmitter(&capture.emitter);
        var cli = cli_mod.CLI.init(testing.allocator, "mere", &.{});
        defer cli.deinit();
        var buffer: [256]u8 = undefined;
        var full: FullStdout = .init(&buffer);
        cli.result_out = &full.writer;
        var probe = command.Command.init(testing.allocator, .{ .name = "probe", .description = "" }, case.handler);
        defer probe.deinit();
        try cli.registerCommand(&probe);

        try testing.expectEqual(case.exit, cli.execute(&.{ "mere", "probe" }, &ctx));
        try testing.expectEqual(case.reported, capture.contains("cannot write to stdout"));
    }
}

test "--sync with --no-sync is refused by name in every command that takes both" {
    const testing = std.testing;
    var h: HelpHarness = undefined;
    try h.init();
    defer h.deinit();
    for ([_][]const u8{ "install", "uninstall", "upgrade", "search", "info" }) |name| {
        try testing.expectEqual(@as(u8, 2), h.run(&.{ "mere", name, "zlib", "--sync", "--no-sync" }));
        try testing.expect(h.capture.contains("--no-sync"));
        try testing.expect(h.capture.contains("it cannot be combined with --sync"));
        h.ctx.resetDiagnostics();
    }
}

test "key fingerprint says what is wrong with a key file" {
    const testing = std.testing;
    const io = mere.path.currentIo();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = path_buf[0..try tmp.dir.realPath(io, &path_buf)];
    var ctx = mere.Context.init(testing.allocator, root);
    defer ctx.deinit();
    try tmp.dir.writeFile(io, .{ .sub_path = "raw.pub", .data = &@as([32]u8, @splat(7)) });
    const key_path = try std.fs.path.join(testing.allocator, &.{ root, "raw.pub" });
    defer testing.allocator.free(key_path);

    const key_command = try key_cmd.createCommand(testing.allocator);
    defer destroyCommandTree(key_command);
    var args = try makeArgs(&.{key_path});
    defer args.deinit();
    const result = try key_command.findSubcommand("fingerprint").?.handler(&ctx, &args);
    defer if (result.message) |message| testing.allocator.free(message);
    try testing.expect(!result.success);
    try testing.expect(std.mem.indexOf(u8, result.message.?, "raw.pub") != null);
    try testing.expect(std.mem.indexOf(u8, result.message.?, "not a Mere public key file") != null);
}

test "a command whose output did not get out whole fails, unless it already did" {
    const testing = std.testing;
    const cases = [_]struct { u8, cli_mod.CLI.Output, u8, ?[]const u8 }{
        .{ 0, .{ .write_failed = false, .result_lost = false, .json = false }, 0, null },
        .{ 0, .{ .write_failed = true, .result_lost = false, .json = false }, 1, "cannot write to stdout" },
        .{ 0, .{ .write_failed = true, .result_lost = true, .json = true }, 1, "cannot write to stdout" },
        .{ 0, .{ .write_failed = false, .result_lost = true, .json = false }, 1, "the output is incomplete" },
        .{ 0, .{ .write_failed = false, .result_lost = true, .json = true }, 0, null },
        .{ 2, .{ .write_failed = true, .result_lost = true, .json = false }, 2, null },
    };
    for (cases) |case| {
        const before, const output, const after, const said = case;
        var ctx = mere.Context.init(testing.allocator, "/test");
        defer ctx.deinit();
        var capture = CaptureEmitter.init(testing.allocator);
        defer capture.deinit();
        ctx.setEmitter(&capture.emitter);
        try testing.expectEqual(after, cli_mod.CLI.finalExitCode(&ctx, before, output));
        for ([_][]const u8{ "cannot write to stdout", "the output is incomplete" }) |text| {
            try testing.expectEqual(said != null and std.mem.eql(u8, said.?, text), capture.contains(text));
        }
    }
}

/// Runs out of memory, then fails with an error whose code gives another exit
/// status than its name.
fn failsWithoutMemory(ctx: *mere.Context, _: *const types.ParsedArgs) mere.errors.MereError!types.CommandResult {
    const failing: *std.testing.FailingAllocator = @ptrCast(@alignCast(ctx.allocator.ptr));
    failing.fail_index = failing.alloc_index;
    return ctx.failWith(error.FileSystem, .{ .subject = "jq", .code = .package_not_found }, "no such package", .{});
}

/// The same, handled the way most commands do it.
fn reportsWithoutMemory(ctx: *mere.Context, args: *const types.ParsedArgs) mere.errors.MereError!types.CommandResult {
    return failsWithoutMemory(ctx, args) catch |err| return try command.errorResult(ctx, err, "cannot find it");
}

test "a failure keeps its exit status when there is no memory for its message" {
    for ([_]command.CommandHandler{ failsWithoutMemory, reportsWithoutMemory }) |handler| {
        try expectStatusKept(handler, &.{ "mere", "probe" });
        try expectStatusKept(handler, &.{ "mere", "--json", "probe" });
    }
}

fn expectStatusKept(handler: command.CommandHandler, argv: []const []const u8) !void {
    const testing = std.testing;
    var failing = testing.FailingAllocator.init(testing.allocator, .{});
    var ctx = mere.Context.init(failing.allocator(), "/test");
    defer ctx.deinit();
    var cli = cli_mod.CLI.init(testing.allocator, "mere", &json_test_flags);
    defer cli.deinit();
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    cli.result_out = &out.writer;
    var probe = command.Command.init(testing.allocator, .{ .name = "probe", .description = "", .result = .profiles }, handler);
    defer probe.deinit();
    try cli.registerCommand(&probe);
    const expected = mere.errors.Code.package_not_found.class().exitCode();
    try testing.expect(expected != command.exitCodeForError(error.FileSystem));
    try testing.expectEqual(expected, cli.execute(argv, &ctx));
}

test "profile create stops when it cannot tell whether the profile exists" {
    const testing = std.testing;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = mere.path.currentIo();
    const root = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(root);
    try tmp.dir.createDirPath(io, "mere/profiles");
    try tmp.dir.writeFile(io, .{ .sub_path = "mere/profiles/work", .data = "" });
    var ctx = mere.Context.init(testing.allocator, root);
    defer ctx.deinit();

    var args = try makeArgs(&.{"work"});
    defer args.deinit();
    const result = try profile_cmd.handleCreate(&ctx, &args);
    defer freeResult(result);
    try testing.expect(!result.success);
    try testing.expect(std.mem.indexOf(u8, result.message.?, "failed to check whether the profile exists") != null);
    try testing.expect(std.mem.endsWith(u8, result.failure.?.subject.?, "/mere/profiles/work"));
}
