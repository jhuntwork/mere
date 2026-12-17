//! `mere explain`: what an error code means, and what to do about it.

const std = @import("std");
const mere = @import("mere");
const types = @import("../types.zig");
const payload = @import("../payload.zig");
const command = @import("../command.zig");
const suggest = @import("../suggest.zig");
const MereError = types.MereError;
const Code = mere.errors.Code;

pub const meta = command.CommandMeta{
    .group = "Introspection",
    .order = 210,
    .name = "explain",
    .description = "Explain an error code: what it means, its exit status, and what to do",
    .result = .explanation,
    .args = &[_]types.Arg{
        .{ .name = "code", .description = "Error code, as a failure's \"code\" under --json gives it (default: list every code)", .required = false },
    },
    .examples = &[_]types.Example{
        .{ .command = "mere explain", .description = "List every error code with its exit status" },
        .{ .command = "mere explain store_locked", .description = "Explain one code in full" },
        .{ .command = "mere --json explain", .description = "Write every code's explanation as JSON" },
    },
};

/// Every code's name, for suggesting the nearest to an unknown one.
const code_names = blk: {
    const codes = std.enums.values(Code);
    var list: [codes.len][]const u8 = undefined;
    for (codes, &list) |code, *name| name.* = @tagName(code);
    break :blk list;
};

pub fn handleExplain(ctx: *mere.Context, args: *const types.ParsedArgs) MereError!types.CommandResult {
    if (args.positional.len > 1) return ctx.failFmt(MereError.InvalidInput, args.positional[1], "explain takes one error code", .{});
    if (args.positional.len == 0) return explain(ctx, std.enums.values(Code), true);

    const name = args.positional[0];
    const code = std.meta.stringToEnum(Code, name) orelse {
        // The suggestion names the root, so that its fix names it too. The
        // record keeps its own copy of the hint.
        var root_buf: [std.fs.max_path_bytes + 16]u8 = undefined;
        const root_flag = mere.errors.rootFlag(&root_buf, ctx.root_path);
        const hint = if (suggest.closest(name, &code_names)) |closest|
            try ctx.allocator.print("mere {s}explain {s}", .{ root_flag, closest })
        else
            try ctx.allocator.print("mere {s}explain (lists every code)", .{root_flag});
        defer ctx.allocator.free(hint);
        return ctx.failWith(MereError.InvalidInput, .{ .subject = name, .hint = hint }, "no error code has this name", .{});
    };
    return explain(ctx, &.{code}, false);
}

fn explain(ctx: *mere.Context, codes: []const Code, all: bool) MereError!types.CommandResult {
    const entries = try ctx.allocator.alloc(payload.Explanation.Entry, codes.len);
    var filled: usize = 0;
    errdefer {
        for (entries[0..filled]) |entry| if (entry.fix) |fix| ctx.allocator.free(fix);
        ctx.allocator.free(entries);
    }
    var hint_buf: [std.fs.max_path_bytes + 64]u8 = undefined;
    var root_buf: [std.fs.max_path_bytes + 16]u8 = undefined;
    const root_flag = mere.errors.rootFlag(&root_buf, ctx.root_path);
    for (codes, entries) |code, *entry| {
        const fix = if (code.hint(&hint_buf, root_flag)) |text| try ctx.allocator.dupe(u8, text) else null;
        entry.* = .{ .code = code, .fix = fix };
        filled += 1;
    }
    return .{ .success = true, .payload = .{ .explanation = .{ .entries = entries, .all = all } } };
}

pub fn createCommand(allocator: std.mem.Allocator) !*command.Command {
    const cmd = try allocator.create(command.Command);
    cmd.* = command.Command.init(allocator, meta, handleExplain);
    return cmd;
}
