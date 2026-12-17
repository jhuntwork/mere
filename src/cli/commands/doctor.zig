//! `mere doctor`: check whether the root is ready to use.

const std = @import("std");
const mere = @import("mere");
const types = @import("../types.zig");
const command = @import("../command.zig");
const MereError = types.MereError;

pub const meta = command.CommandMeta{
    .group = "Introspection",
    .order = 205,
    .name = "doctor",
    .description = "Check the root: its configuration, repositories, store, /etc and what mere shell needs",
    .result = .doctor,
    .examples = &[_]types.Example{
        .{ .command = "mere doctor", .description = "Check everything, without the network and without changing anything" },
        .{ .command = "mere --json doctor", .description = "The same checks as JSON, for a script to act on" },
    },
};

pub fn handleDoctor(ctx: *mere.Context, args: *const types.ParsedArgs) MereError!types.CommandResult {
    _ = args;
    return finish(try mere.doctor.run(ctx, .{}));
}

/// The report is the result whatever it found; a problem also makes it a
/// failure, as `store verify`'s issues do.
pub fn finish(report: *mere.doctor.Report) types.CommandResult {
    const problems = report.count(.problem);
    return .{
        .success = problems == 0,
        .exit_code = if (problems == 0) 0 else 1,
        .failure = if (problems == 0) null else .{ .code = .failed, .summary = if (problems == 1) "doctor found a problem" else "doctor found problems" },
        .payload = .{ .doctor = report },
    };
}

pub fn createCommand(allocator: std.mem.Allocator) !*command.Command {
    const cmd = try allocator.create(command.Command);
    cmd.* = command.Command.init(allocator, meta, handleDoctor);
    return cmd;
}
