const std = @import("std");
const mere = @import("mere");
const types = @import("types.zig");
const MereError = mere.errors.MereError;
const help = @import("help.zig");
const payload = @import("payload.zig");

pub const build_zon = @import("build_zon");
pub const user_agent: [*:0]const u8 = "mere/" ++ build_zon.version;

/// Command metadata - defines a command's interface
pub const CommandMeta = struct {
    name: []const u8,
    description: []const u8,
    args: []const types.Arg = &[_]types.Arg{},
    flags: []const types.Flag = &[_]types.Flag{},
    hidden: bool = false,
    group: ?[]const u8 = null,
    order: u8 = 50,
    /// The payload a successful run returns. A command with one supports
    /// `--json`; one without refuses it.
    result: ?payload.Tag = null,
    /// Invocations to show in help and `describe`, safest first: a preview
    /// before the change it previews.
    examples: []const types.Example = &.{},
};

/// Command handler function type
pub const CommandHandler = *const fn (ctx: *mere.Context, args: *const types.ParsedArgs) MereError!types.CommandResult;

/// Command definition
pub const Command = struct {
    meta: CommandMeta,
    handler: CommandHandler,
    subcommands: std.StringHashMap(*const Command),
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator, meta: CommandMeta, handler: CommandHandler) Command {
        return Command{
            .meta = meta,
            .handler = handler,
            .subcommands = std.StringHashMap(*const Command).init(allocator),
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *Command) void {
        self.subcommands.deinit();
    }

    /// Add a subcommand to this command
    pub fn addSubcommand(self: *Command, subcommand: *const Command) !void {
        try self.subcommands.put(subcommand.meta.name, subcommand);
    }

    /// Find a subcommand by name
    pub fn findSubcommand(self: *const Command, name: []const u8) ?*const Command {
        return self.subcommands.get(name);
    }

    /// Get all subcommand names and descriptions
    pub fn getSubcommands(self: *const Command, allocator: std.mem.Allocator) !struct {
        names: [][]const u8,
        descriptions: [][]const u8,
        groups: []?[]const u8,
    } {
        var names = std.ArrayList([]const u8).empty;
        defer names.deinit(allocator);
        var descriptions = std.ArrayList([]const u8).empty;
        defer descriptions.deinit(allocator);
        var groups = std.ArrayList(?[]const u8).empty;
        defer groups.deinit(allocator);
        var orders = std.ArrayList(u8).empty;
        defer orders.deinit(allocator);

        var iterator = self.subcommands.iterator();
        while (iterator.next()) |entry| {
            const cmd = entry.value_ptr.*;
            if (!cmd.meta.hidden) {
                try names.append(allocator, cmd.meta.name);
                try descriptions.append(allocator, cmd.meta.description);
                try groups.append(allocator, cmd.meta.group);
                try orders.append(allocator, cmd.meta.order);
            }
        }

        const sort_context = struct {
            names_slice: [][]const u8,
            descriptions_slice: [][]const u8,
            groups_slice: []?[]const u8,
            orders_slice: []u8,

            pub fn lessThan(ctx: @This(), a: usize, b: usize) bool {
                if (ctx.orders_slice[a] != ctx.orders_slice[b])
                    return ctx.orders_slice[a] < ctx.orders_slice[b];
                return std.mem.lessThan(u8, ctx.names_slice[a], ctx.names_slice[b]);
            }

            pub fn swap(ctx: @This(), a: usize, b: usize) void {
                std.mem.swap([]const u8, &ctx.names_slice[a], &ctx.names_slice[b]);
                std.mem.swap([]const u8, &ctx.descriptions_slice[a], &ctx.descriptions_slice[b]);
                std.mem.swap(?[]const u8, &ctx.groups_slice[a], &ctx.groups_slice[b]);
                std.mem.swap(u8, &ctx.orders_slice[a], &ctx.orders_slice[b]);
            }
        }{
            .names_slice = names.items,
            .descriptions_slice = descriptions.items,
            .groups_slice = groups.items,
            .orders_slice = orders.items,
        };
        std.mem.sortContext(0, names.items.len, sort_context);

        return .{
            .names = try allocator.dupe([]const u8, names.items),
            .descriptions = try allocator.dupe([]const u8, descriptions.items),
            .groups = try allocator.dupe(?[]const u8, groups.items),
        };
    }

    /// The first required positional argument the invocation did not supply,
    /// so a usage error can name it.
    pub fn firstMissingArg(self: *const Command, args: *const types.ParsedArgs) ?types.Arg {
        var required_index: usize = 0;
        for (self.meta.args) |arg| {
            if (!arg.required) continue;
            if (required_index >= args.positional.len) return arg;
            required_index += 1;
        }
        return null;
    }

    /// The first required flag the invocation did not supply.
    pub fn firstMissingFlag(self: *const Command, args: *const types.ParsedArgs) ?types.Flag {
        for (self.meta.flags) |flag| {
            if (flag.required and args.getFlag(flag.name) == null) return flag;
        }
        return null;
    }
};

/// Command registry for auto-discovery and routing
pub const CommandRegistry = struct {
    commands: std.StringHashMap(*const Command),
    allocator: std.mem.Allocator,
    root_command: ?*const Command,

    pub fn init(allocator: std.mem.Allocator) CommandRegistry {
        return CommandRegistry{
            .commands = std.StringHashMap(*const Command).init(allocator),
            .allocator = allocator,
            .root_command = null,
        };
    }

    pub fn deinit(self: *CommandRegistry) void {
        self.commands.deinit();
    }

    /// Register a command
    pub fn register(self: *CommandRegistry, command: *const Command) !void {
        try self.commands.put(command.meta.name, command);
    }

    /// Set the root command
    pub fn setRoot(self: *CommandRegistry, command: *const Command) void {
        self.root_command = command;
    }

    /// Find a command by path (e.g., ["dev", "import"])
    pub fn findCommand(self: *CommandRegistry, command_path: []const []const u8) ?*const Command {
        if (command_path.len == 0) {
            return self.root_command;
        }

        var current = self.commands.get(command_path[0]);
        if (current == null) {
            return null;
        }

        // Navigate down the command tree
        for (command_path[1..]) |part| {
            current = current.?.findSubcommand(part);
            if (current == null) {
                return null;
            }
        }

        return current;
    }

    /// Get all top-level command names and descriptions
    pub fn getTopLevelCommands(self: *CommandRegistry, allocator: std.mem.Allocator) !struct {
        names: [][]const u8,
        descriptions: [][]const u8,
        groups: []?[]const u8,
    } {
        var names = std.ArrayList([]const u8).empty;
        defer names.deinit(allocator);
        var descriptions = std.ArrayList([]const u8).empty;
        defer descriptions.deinit(allocator);
        var groups = std.ArrayList(?[]const u8).empty;
        defer groups.deinit(allocator);
        var orders = std.ArrayList(u8).empty;
        defer orders.deinit(allocator);

        var iterator = self.commands.iterator();
        while (iterator.next()) |entry| {
            const cmd = entry.value_ptr.*;
            if (!cmd.meta.hidden) {
                try names.append(allocator, cmd.meta.name);
                try descriptions.append(allocator, cmd.meta.description);
                try groups.append(allocator, cmd.meta.group);
                try orders.append(allocator, cmd.meta.order);
            }
        }

        const sort_context = struct {
            names_slice: [][]const u8,
            descriptions_slice: [][]const u8,
            groups_slice: []?[]const u8,
            orders_slice: []u8,

            pub fn lessThan(ctx: @This(), a: usize, b: usize) bool {
                if (ctx.orders_slice[a] != ctx.orders_slice[b])
                    return ctx.orders_slice[a] < ctx.orders_slice[b];
                return std.mem.lessThan(u8, ctx.names_slice[a], ctx.names_slice[b]);
            }

            pub fn swap(ctx: @This(), a: usize, b: usize) void {
                std.mem.swap([]const u8, &ctx.names_slice[a], &ctx.names_slice[b]);
                std.mem.swap([]const u8, &ctx.descriptions_slice[a], &ctx.descriptions_slice[b]);
                std.mem.swap(?[]const u8, &ctx.groups_slice[a], &ctx.groups_slice[b]);
                std.mem.swap(u8, &ctx.orders_slice[a], &ctx.orders_slice[b]);
            }
        }{
            .names_slice = names.items,
            .descriptions_slice = descriptions.items,
            .groups_slice = groups.items,
            .orders_slice = orders.items,
        };
        std.mem.sortContext(0, names.items.len, sort_context);

        return .{
            .names = try allocator.dupe([]const u8, names.items),
            .descriptions = try allocator.dupe([]const u8, descriptions.items),
            .groups = try allocator.dupe(?[]const u8, groups.items),
        };
    }
};

/// The exit status for an error that reached a command boundary without a
/// record of its own.
pub fn exitCodeForError(err: anyerror) u8 {
    return mere.errors.Code.of(err).class().exitCode();
}

/// Acquire the store lock for a mutating command. On success returns null
/// and the caller must `defer ctx.releaseStoreLock()`. On failure returns
/// a CommandResult the handler should return immediately.
pub fn acquireStoreLockOrResult(ctx: *mere.Context) !?types.CommandResult {
    ctx.acquireStoreLock() catch |err| {
        ctx.recordStoreLockFailure(err, err);
        return try errorResult(ctx, err, null);
    };
    return null;
}

/// Map an error caught at a CLI command boundary into a failed CommandResult.
///
/// The message is `message_override`, or the generic text for `err`, followed
/// by the subject and details the failing call recorded with `ctx.fail` or
/// `ctx.setDiagnosticContext`. A record bound to a different error is stale
/// and left out. The exit status comes from the record's code, else from
/// `Code.of(err)`, so it never depends on which command surfaced the error.
/// Notes carry the frames added with `ctx.addContext` and a hint.
///
/// This never fails, so a handler's `try` cannot replace the error it reports:
/// without memory for the message, the result keeps the code, its exit status
/// and the generic text.
pub fn errorResult(ctx: *mere.Context, err: anyerror, message_override: ?[]const u8) error{}!types.CommandResult {
    const record: mere.errors.DiagnosticContext = blk: {
        const d = ctx.diagnostic_context orelse break :blk .{};
        if (d.explains(err)) break :blk d;
        ctx.debug("dropping a stale diagnostic recorded for {s}; the command failed with {s}", .{ @errorName(d.err.?), @errorName(err) });
        break :blk .{};
    };
    const code = record.code orelse mere.errors.Code.of(err);
    const generic = (if (record.code) |recorded| recorded.summary() else null) orelse
        mere.errors.getUserFriendlyMessage(err);
    return fullErrorResult(ctx, record, code, message_override orelse generic) catch |failed| switch (failed) {
        // The caller may free its override, so only the generic text is safe
        // to keep.
        error.OutOfMemory => .{
            .success = false,
            .exit_code = code.class().exitCode(),
            .failure = .{ .code = code, .summary = generic },
        },
    };
}

fn fullErrorResult(ctx: *mere.Context, record: mere.errors.DiagnosticContext, code: mere.errors.Code, user_message: []const u8) error{OutOfMemory}!types.CommandResult {
    const message = try record.toErrorContext().formatWithMessage(ctx.allocator, user_message);
    errdefer ctx.allocator.free(message);

    // Notes and the failure's parts live in the diagnostic arena, which
    // outlives rendering, so every caller can keep freeing only the message.
    const arena = ctx.getDiagArena();
    var notes: std.ArrayList([]const u8) = .empty;
    const frames = try arena.alloc([]const u8, record.frameSlice().len);
    for (record.frameSlice(), frames) |frame, *copy| {
        copy.* = try arena.dupe(u8, frame);
        try notes.append(arena, try arena.print("while {s}", .{frame}));
    }
    var hint_buf: [std.fs.max_path_bytes + 64]u8 = undefined;
    var root_buf: [std.fs.max_path_bytes + 16]u8 = undefined;
    const root_flag = mere.errors.rootFlag(&root_buf, ctx.root_path);
    const hint_text = record.hint orelse code.hint(&hint_buf, root_flag);
    // The default hint is written into `hint_buf`, so it is copied out.
    const hint = if (hint_text) |text| try arena.dupe(u8, text) else null;
    if (hint) |text| try notes.append(arena, try arena.print("fix: {s}", .{text}));
    // The catch-all code says nothing the error line does not. The root is
    // named so that the explanation's fix names it too.
    if (code != .failed) try notes.append(arena, try arena.print("see: mere {s}explain {s}", .{ root_flag, @tagName(code) }));

    return types.CommandResult{
        .success = false,
        .exit_code = code.class().exitCode(),
        .message = message,
        .notes = notes.items,
        .failure = .{
            .code = code,
            .summary = try arena.dupe(u8, user_message),
            .subject = if (record.subject) |text| try arena.dupe(u8, text) else null,
            .detail = if (record.details) |text| try arena.dupe(u8, text) else null,
            .frames = frames,
            .hint = hint,
        },
    };
}

test "errorResult preserves the standard vocabulary's exit-code classes" {
    const testing = std.testing;
    var ctx = mere.Context.init(testing.allocator, "/test");
    defer ctx.deinit();

    const cases = [_]struct { err: anyerror, exit_code: u8 }{
        .{ .err = error.InvalidInput, .exit_code = 2 },
        .{ .err = error.PermissionDenied, .exit_code = 13 },
        .{ .err = error.OutOfMemory, .exit_code = 12 },
        .{ .err = error.OutOfDisk, .exit_code = 12 },
        .{ .err = error.TooManyFiles, .exit_code = 12 },
    };
    for (cases) |case| {
        const result = try errorResult(&ctx, case.err, null);
        defer ctx.allocator.free(result.message.?);
        try testing.expectEqual(case.exit_code, result.exit_code);
        try testing.expect(!result.success);
    }
}

test "errorResult folds existing diagnostic context into the message" {
    const testing = std.testing;
    var ctx = mere.Context.init(testing.allocator, "/test");
    defer ctx.deinit();

    ctx.setDiagnosticContext("my-package", "extra detail");
    const result = try errorResult(&ctx, error.FileSystem, null);
    defer ctx.allocator.free(result.message.?);

    try testing.expect(std.mem.indexOf(u8, result.message.?, "my-package") != null);
    try testing.expect(std.mem.indexOf(u8, result.message.?, "extra detail") != null);
}

test "errorResult takes the exit status from a recorded code over the error's own" {
    const testing = std.testing;
    var ctx = mere.Context.init(testing.allocator, "/r");
    defer ctx.deinit();

    const err = ctx.failWith(error.FileSystem, .{ .code = .profile_not_found, .subject = "work" }, "no such profile", .{});
    const result = try errorResult(&ctx, err, null);
    defer ctx.allocator.free(result.message.?);
    try testing.expectEqual(@as(u8, 6), result.exit_code);
    try testing.expectEqual(@as(usize, 2), result.notes.len);
    try testing.expectEqualStrings("fix: mere --root /r profile list", result.notes[0]);
    try testing.expectEqualStrings("see: mere --root /r explain profile_not_found", result.notes[1]);
}

test "errorResult keeps the failure's parts beside the message built from them" {
    const testing = std.testing;
    var ctx = mere.Context.init(testing.allocator, "/r");
    defer ctx.deinit();

    var err = ctx.failWith(error.FileSystem, .{ .code = .profile_not_found, .subject = "work" }, "no {s} directory", .{"profile"});
    err = ctx.addContext(err, "listing packages of {s}", .{"work"});
    err = ctx.addContext(err, "running {s}", .{"profile packages"});
    const result = try errorResult(&ctx, err, null);
    defer ctx.allocator.free(result.message.?);

    const failure = result.failure.?;
    try testing.expectEqual(mere.errors.Code.profile_not_found, failure.code);
    try testing.expectEqual(failure.code.class().exitCode(), result.exit_code);
    // profile_not_found has no summary of its own, so the error's generic
    // text is the summary.
    try testing.expect(mere.errors.Code.profile_not_found.summary() == null);
    try testing.expectEqualStrings(mere.errors.getUserFriendlyMessage(error.FileSystem), failure.summary);
    try testing.expectEqualStrings("work", failure.subject.?);
    try testing.expectEqualStrings("no profile directory", failure.detail.?);
    try testing.expectEqual(@as(usize, 2), failure.frames.len);
    try testing.expectEqualStrings("listing packages of work", failure.frames[0]);
    try testing.expectEqualStrings("running profile packages", failure.frames[1]);
    try testing.expectEqualStrings("mere --root /r profile list", failure.hint.?);

    // The human error line and notes are built from the same parts.
    const expected = try std.fmt.allocPrint(testing.allocator, "{s}: \"work\" - no profile directory", .{failure.summary});
    defer testing.allocator.free(expected);
    try testing.expectEqualStrings(expected, result.message.?);
    try testing.expectEqual(@as(usize, 4), result.notes.len);
    try testing.expectEqualStrings("while listing packages of work", result.notes[0]);
    try testing.expectEqualStrings("fix: mere --root /r profile list", result.notes[2]);
    try testing.expectEqualStrings("see: mere --root /r explain profile_not_found", result.notes[3]);
}

test "errorResult without a record still names the failure's code and summary" {
    const testing = std.testing;
    var ctx = mere.Context.init(testing.allocator, "/test");
    defer ctx.deinit();

    const result = try errorResult(&ctx, error.OutOfMemory, null);
    defer ctx.allocator.free(result.message.?);
    const failure = result.failure.?;
    try testing.expectEqual(mere.errors.Code.resources, failure.code);
    try testing.expectEqualStrings(result.message.?, failure.summary);
    try testing.expect(failure.subject == null);
    try testing.expect(failure.detail == null);
    try testing.expectEqual(@as(usize, 0), failure.frames.len);
    // `resources` has no default hint, so there is none; the only note
    // points at its explanation.
    try testing.expect(failure.hint == null);
    try testing.expectEqual(@as(usize, 1), result.notes.len);
    try testing.expectEqualStrings("see: mere --root /test explain resources", result.notes[0]);
}

test "errorResult points at no explanation for the catch-all code" {
    const testing = std.testing;
    var ctx = mere.Context.init(testing.allocator, "/test");
    defer ctx.deinit();

    const result = try errorResult(&ctx, error.FileNotFound, null);
    defer ctx.allocator.free(result.message.?);
    try testing.expectEqual(mere.errors.Code.failed, result.failure.?.code);
    try testing.expectEqual(@as(usize, 0), result.notes.len);
}

test "errorResult uses message_override for errors the generic table doesn't know" {
    const testing = std.testing;
    var ctx = mere.Context.init(testing.allocator, "/test");
    defer ctx.deinit();

    const result = try errorResult(&ctx, error.GenerationNotFound, "generation not found");
    defer ctx.allocator.free(result.message.?);

    try testing.expect(std.mem.indexOf(u8, result.message.?, "generation not found") != null);
}
