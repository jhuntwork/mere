//! Integers as text, for the segments of a message.

const std = @import("std");

/// Room for any integer of up to 64 bits in decimal, sign included:
/// u64's largest value and i64's smallest both take 20 bytes.
pub const DecimalBuffer = [20]u8;

/// `value` in decimal, written into `buffer`. It cannot fail, so callers
/// need no error branch for text that is only a count.
pub fn decimal(buffer: *DecimalBuffer, value: anytype) []const u8 {
    comptime {
        const info = @typeInfo(@TypeOf(value)).int;
        if (info.bits > 64) @compileError("decimal holds integers of up to 64 bits");
    }
    return buffer[0..std.fmt.printInt(buffer, value, 10, .lower, .{})];
}

test "decimal writes the widest 64-bit values and small ones" {
    var buffer: DecimalBuffer = undefined;
    try std.testing.expectEqualStrings("18446744073709551615", decimal(&buffer, @as(u64, std.math.maxInt(u64))));
    try std.testing.expectEqualStrings("-9223372036854775808", decimal(&buffer, @as(i64, std.math.minInt(i64))));
    try std.testing.expectEqualStrings("0", decimal(&buffer, @as(usize, 0)));
    try std.testing.expectEqualStrings("42", decimal(&buffer, @as(u32, 42)));
}
