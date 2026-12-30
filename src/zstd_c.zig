const std = @import("std");
const errors = @import("errors.zig");

const c = @import("c_zstd");

/// Zstd compression operations error set
///
/// Standard Errors:
/// - OutOfMemory: Memory allocation failed during compression operations
/// - FileSystem: writing compressed data failed
/// - Internal: Zstd stream initialization or compression operation failed (was InitFailed, CompressFailed)
const Std = errors.StandardErrors;
pub const ZstdError = Std.OutOfMemory || Std.FileSystem || Std.Internal;

pub const StreamCompressor = struct {
    allocator: std.mem.Allocator,
    out_w: *std.Io.Writer,
    zcs: *c.ZSTD_CStream,
    out_buf: []u8,
    finished: bool = false,

    pub fn init(allocator: std.mem.Allocator, out_w: *std.Io.Writer) !StreamCompressor {
        const zcs = c.ZSTD_createCStream() orelse return ZstdError.OutOfMemory;
        errdefer _ = c.ZSTD_freeCStream(zcs);

        const init_res = c.ZSTD_initCStream(zcs, 3);
        if (c.ZSTD_isError(init_res) != 0) {
            return ZstdError.Internal;
        }

        const out_size = @as(usize, c.ZSTD_CStreamOutSize());
        const out_buf = try allocator.alloc(u8, out_size);
        errdefer allocator.free(out_buf);

        return .{
            .allocator = allocator,
            .out_w = out_w,
            .zcs = zcs,
            .out_buf = out_buf,
        };
    }

    pub fn deinit(self: *StreamCompressor) void {
        self.allocator.free(self.out_buf);
        _ = c.ZSTD_freeCStream(self.zcs);
    }

    pub fn write(self: *StreamCompressor, input: []const u8) !void {
        var in_buf_c = c.ZSTD_inBuffer{
            .src = input.ptr,
            .size = input.len,
            .pos = 0,
        };

        while (in_buf_c.pos < in_buf_c.size) {
            var out_buf_c = c.ZSTD_outBuffer{
                .dst = self.out_buf.ptr,
                .size = self.out_buf.len,
                .pos = 0,
            };

            const rc = c.ZSTD_compressStream(self.zcs, &out_buf_c, &in_buf_c);
            if (c.ZSTD_isError(rc) != 0) {
                return ZstdError.Internal;
            }

            if (out_buf_c.pos != 0) {
                self.out_w.writeAll(self.out_buf[0..out_buf_c.pos]) catch |err| {
                    return mapWriterError(err);
                };
            }
        }
    }

    pub fn finish(self: *StreamCompressor) !void {
        if (self.finished) return;

        while (true) {
            var out_buf_c = c.ZSTD_outBuffer{
                .dst = self.out_buf.ptr,
                .size = self.out_buf.len,
                .pos = 0,
            };

            const rc = c.ZSTD_endStream(self.zcs, &out_buf_c);
            if (c.ZSTD_isError(rc) != 0) {
                return ZstdError.Internal;
            }

            if (out_buf_c.pos != 0) {
                self.out_w.writeAll(self.out_buf[0..out_buf_c.pos]) catch |err| {
                    return mapWriterError(err);
                };
            }

            if (rc == 0) break;
        }

        self.finished = true;
    }
};

fn mapWriterError(err: anyerror) ZstdError {
    return switch (err) {
        error.OutOfMemory => ZstdError.OutOfMemory,
        else => ZstdError.FileSystem,
    };
}

pub fn compressOneShot(allocator: std.mem.Allocator, input: []const u8) ![]u8 {
    const bound = @as(usize, c.ZSTD_compressBound(@as(usize, input.len)));
    const dst = try allocator.alloc(u8, bound);
    errdefer allocator.free(dst);
    const res = @as(usize, c.ZSTD_compress(dst.ptr, @as(usize, dst.len), input.ptr, @as(usize, input.len), 3));
    if (c.ZSTD_isError(res) != 0) return ZstdError.Internal;
    // Resize the allocation to the actual compressed size so callers can free safely.
    const final_buf = try allocator.realloc(dst, res);
    return final_buf;
}

fn expectRoundTrip(compressed: []const u8, original: []const u8) !void {
    const out = try std.testing.allocator.alloc(u8, original.len + 1);
    defer std.testing.allocator.free(out);
    const len = c.ZSTD_decompress(out.ptr, out.len, compressed.ptr, compressed.len);
    try std.testing.expectEqual(@as(c_uint, 0), c.ZSTD_isError(len));
    try std.testing.expectEqualSlices(u8, original, out[0..len]);
}

test "what is compressed decompresses to the same bytes" {
    const allocator = std.testing.allocator;
    var every_byte: [256]u8 = undefined;
    for (&every_byte, 0..) |*byte, value| byte.* = @intCast(value);
    // Larger than the buffers zstd works with, and not all alike.
    const large = try allocator.alloc(u8, 1024 * 1024 + 17);
    defer allocator.free(large);
    var random = std.Random.DefaultPrng.init(1);
    random.random().bytes(large[0 .. large.len / 2]);
    @memset(large[large.len / 2 ..], 'a');

    for ([_][]const u8{ "", "text", &every_byte, large }) |original| {
        const whole = try compressOneShot(allocator, original);
        defer allocator.free(whole);
        try expectRoundTrip(whole, original);

        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        var compressor = try StreamCompressor.init(allocator, &out.writer);
        defer compressor.deinit();
        var rest = original;
        while (rest.len > 0) {
            const part = rest[0..@min(rest.len, 100_000)];
            try compressor.write(part);
            rest = rest[part.len..];
        }
        try compressor.finish();
        try expectRoundTrip(out.written(), original);
    }
}

test "compressing without memory fails and frees everything" {
    const allocator = std.testing.failing_allocator;
    try std.testing.expectError(error.OutOfMemory, compressOneShot(allocator, "text"));
    var out: std.Io.Writer.Discarding = .init(&.{});
    try std.testing.expectError(error.OutOfMemory, StreamCompressor.init(allocator, &out.writer));
}
