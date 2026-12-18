//! `mere help <topic>`: a guide to something no single command's help
//! covers. The CLI answers `mere help` alone, and `mere help <command>`,
//! with help text itself; what reaches this handler is a topic, or, under
//! `--json`, the request for every topic.

const std = @import("std");
const mere = @import("mere");
const types = @import("../types.zig");
const command = @import("../command.zig");
const topics = @import("../topics.zig");
const MereError = types.MereError;

pub const meta = command.CommandMeta{
    .group = "Introspection",
    .order = 220,
    .name = "help",
    .description = "Show a guide to a topic (" ++ topics.name_list ++ "), or a command's help",
    .result = .help_topics,
    .args = &[_]types.Arg{
        .{ .name = "topic", .description = "Topic, or a command to show the help of (default: this list of commands)", .required = false },
    },
    .examples = &[_]types.Example{
        .{ .command = "mere help profiles", .description = "Read the guide to profiles and generations" },
        .{ .command = "mere help install", .description = "Show a command's help, as mere install --help does" },
        .{ .command = "mere --json help", .description = "Write every topic as JSON" },
    },
};

pub fn handleHelp(ctx: *mere.Context, args: *const types.ParsedArgs) MereError!types.CommandResult {
    if (args.positional.len > 1) return ctx.failFmt(MereError.InvalidInput, args.positional[1], "help takes one topic", .{});
    if (args.positional.len == 0) return .{ .success = true, .payload = .{ .help_topics = .{ .topics = &topics.all, .all = true } } };

    const name = args.positional[0];
    const topic = topics.find(name) orelse {
        return ctx.failFmt(MereError.InvalidInput, name, "no help topic has this name; the topics are {s}", .{topics.name_list});
    };
    return .{ .success = true, .payload = .{ .help_topics = .{ .topics = topic[0..1], .all = false } } };
}

pub fn createCommand(allocator: std.mem.Allocator) !*command.Command {
    const cmd = try allocator.create(command.Command);
    cmd.* = command.Command.init(allocator, meta, handleHelp);
    return cmd;
}
