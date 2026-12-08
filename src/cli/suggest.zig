//! "Did you mean" suggestions for mistyped commands and flags.
//!
//! A wrong guess should cost one round trip, not a search through the help
//! text: when a token is close to exactly what the surface offers, the usage
//! error names it. "Close" is optimal string alignment distance (Levenshtein
//! plus adjacent transposition), so `isntall` reaches `install` in one edit.

const std = @import("std");

/// Longest name considered. Command and flag names are far shorter; anything
/// longer is not a typo of one of them.
const max_len = 64;

/// The candidate closest to `input`, or null when none is close enough to be
/// a plausible typo. Ties go to the earliest candidate, so callers that pass
/// names in a stable order get a stable answer.
pub fn closest(input: []const u8, candidates: []const []const u8) ?[]const u8 {
    if (input.len == 0 or input.len > max_len) return null;
    const limit = threshold(input.len);

    var best: ?[]const u8 = null;
    var best_distance: usize = limit + 1;
    for (candidates) |candidate| {
        if (candidate.len == 0 or candidate.len > max_len) continue;
        if (std.mem.eql(u8, candidate, input)) continue;
        const d = distance(input, candidate);
        if (d < best_distance) {
            best = candidate;
            best_distance = d;
        }
    }
    return best;
}

/// Edits allowed before a candidate stops looking like a typo. Short names
/// get one edit, so `ls` does not suggest `rm`.
fn threshold(len: usize) usize {
    if (len <= 4) return 1;
    if (len <= 8) return 2;
    return 3;
}

/// Optimal string alignment distance between two strings of at most
/// `max_len` bytes.
fn distance(a: []const u8, b: []const u8) usize {
    std.debug.assert(a.len <= max_len and b.len <= max_len);
    var rows: [3][max_len + 1]usize = undefined;
    var prev2 = &rows[0];
    var prev = &rows[1];
    var cur = &rows[2];

    for (0..b.len + 1) |j| prev[j] = j;
    for (1..a.len + 1) |i| {
        cur[0] = i;
        for (1..b.len + 1) |j| {
            const cost: usize = if (a[i - 1] == b[j - 1]) 0 else 1;
            var d = @min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + cost);
            if (i > 1 and j > 1 and a[i - 1] == b[j - 2] and a[i - 2] == b[j - 1]) {
                d = @min(d, prev2[j - 2] + 1);
            }
            cur[j] = d;
        }
        const recycled = prev2;
        prev2 = prev;
        prev = cur;
        cur = recycled;
    }
    return prev[b.len];
}

test "distance counts substitutions, insertions, deletions and transpositions" {
    const testing = std.testing;
    try testing.expectEqual(@as(usize, 0), distance("install", "install"));
    try testing.expectEqual(@as(usize, 1), distance("isntall", "install"));
    try testing.expectEqual(@as(usize, 1), distance("lst", "list"));
    try testing.expectEqual(@as(usize, 1), distance("instal", "install"));
    try testing.expectEqual(@as(usize, 1), distance("dry-rum", "dry-run"));
    try testing.expectEqual(@as(usize, 3), distance("", "abc"));
}

test "closest suggests a near miss and nothing for an unrelated token" {
    const testing = std.testing;
    const commands = [_][]const u8{ "install", "uninstall", "upgrade", "search", "sync" };
    try testing.expectEqualStrings("install", closest("isntall", &commands).?);
    try testing.expectEqualStrings("upgrade", closest("upgrdae", &commands).?);
    try testing.expectEqualStrings("search", closest("serach", &commands).?);
    try testing.expect(closest("bogus", &commands) == null);
    try testing.expect(closest("", &commands) == null);
}

test "closest keeps short tokens to a single edit" {
    const testing = std.testing;
    const names = [_][]const u8{ "rm", "list" };
    try testing.expectEqualStrings("list", closest("lst", &names).?);
    try testing.expect(closest("cp", &names) == null);
}

test "closest does not suggest the token itself" {
    const names = [_][]const u8{"install"};
    try std.testing.expect(closest("install", &names) == null);
}
