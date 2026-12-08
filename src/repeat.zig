//! Comptime repetition of a string or byte pattern.
//!
//! Zig 0.17 removed the `**` array-repetition operator. `@splat` covers a
//! single repeated element; this covers the rest, mostly fixture strings
//! such as a 64-character hash (`repeat("a", 64)`).

const std = @import("std");

/// `s` repeated `n` times, as a null-terminated array that coerces to a
/// slice and concatenates with `++`, as the string literal it replaces did.
pub fn repeat(comptime s: []const u8, comptime n: usize) *const [s.len * n:0]u8 {
    return comptime blk: {
        @setEvalBranchQuota(1000 + 2 * n);
        var buf: [s.len * n:0]u8 = undefined;
        for (0..n) |i| @memcpy(buf[i * s.len ..][0..s.len], s);
        const final = buf;
        break :blk &final;
    };
}

test "repeat builds strings and byte patterns at comptime" {
    try std.testing.expectEqualStrings("ababab", repeat("ab", 3));
    try std.testing.expectEqualStrings("pre-aa-post", "pre-" ++ repeat("a", 2) ++ "-post");
    try std.testing.expectEqualSlices(u8, &.{ 0, 0xff, 0, 0xff }, repeat(&.{ 0, 0xff }, 2));
    try std.testing.expectEqual(@as(usize, 64), repeat("a", 64).len);
    try std.testing.expectEqual(@as(usize, 0), repeat("a", 0).len);
    try std.testing.expectEqual(@as(usize, 4096), repeat("x", 4096).len);
}
