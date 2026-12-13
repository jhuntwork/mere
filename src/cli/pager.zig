//! Writing a long result, such as a diff, through a pager on a terminal.

const std = @import("std");
const mere = @import("mere");
const path = mere.path;

pub const Error = error{ OutOfMemory, PagerFailed };

/// Write `bytes` as they are. On a terminal they go through `$PAGER`, then
/// `less`, then `more`, whichever runs first, and to `out` if none does;
/// otherwise straight to `out`.
pub fn write(out: *std.Io.Writer, terminal: bool, bytes: []const u8) (Error || std.Io.Writer.Error)!void {
    if (terminal) {
        // What is already buffered comes before the pager's output.
        try out.flush();
        if (std.c.getenv("PAGER")) |pager| {
            const command = std.mem.span(pager);
            if (command.len > 0 and try page(&.{ "sh", "-c", command }, bytes)) return;
        }
        if (try page(&.{"less"}, bytes)) return;
        if (try page(&.{"more"}, bytes)) return;
    }
    try out.writeAll(bytes);
}

/// Run `argv` with `input` on its stdin and the terminal as its stdout. False
/// when it is not installed or does not exit 0.
fn page(argv: []const []const u8, input: []const u8) Error!bool {
    const io = path.currentIo();
    var child = std.process.spawn(io, .{
        .argv = argv,
        .stdin = .pipe,
        .stdout = .inherit,
        .stderr = .inherit,
    }) catch |err| return switch (err) {
        error.FileNotFound => false,
        else => failed(err),
    };
    defer child.kill(io);

    if (child.stdin) |stdin_file| {
        stdin_file.writeStreamingAll(io, input) catch |err| switch (err) {
            // The user quit the pager before reading everything.
            error.BrokenPipe => {},
            else => return failed(err),
        };
        stdin_file.close(io);
        child.stdin = null;
    }

    const term = child.wait(io) catch |err| return failed(err);
    return switch (term) {
        .exited => |code| code == 0,
        else => false,
    };
}

fn failed(err: anyerror) Error {
    return if (err == error.OutOfMemory) error.OutOfMemory else error.PagerFailed;
}
