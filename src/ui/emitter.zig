const events = @import("events.zig");

pub const Emitter = struct {
    emitFn: *const fn (self: *Emitter, event: events.Event) void,
    /// Optional: send output that normally goes to stdout to stderr instead,
    /// until called again with `false`. Emitters without a stdout ignore it.
    routeFn: ?*const fn (self: *Emitter, to_stderr: bool) anyerror!void = null,
    /// Whether part of the command's result could not be made, as when memory
    /// runs out. A failed write is not counted: the stream remembers it.
    result_lost: bool = false,

    pub fn emit(self: *Emitter, event: events.Event) void {
        self.emitFn(self, event);
    }

    /// Routes even when flushing the output written so far fails, and then
    /// returns that error.
    pub fn routeOutputToStderr(self: *Emitter, to_stderr: bool) anyerror!void {
        if (self.routeFn) |route| try route(self, to_stderr);
    }
};

pub const NoopEmitter = struct {
    emitter: Emitter,

    pub fn init() NoopEmitter {
        var self = NoopEmitter{ .emitter = undefined };
        self.emitter = .{ .emitFn = emit };
        return self;
    }

    fn emit(_: *Emitter, _: events.Event) void {}
};

test "NoopEmitter emit is safe" {
    var noop = NoopEmitter.init();
    var event = events.Event.init(1, .log_line);
    event.message = "hello";
    noop.emitter.emit(event);
}
