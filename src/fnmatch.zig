//! Shell-style matching for recipe `files` patterns: fnmatch(3) with
//! FNM_PATHNAME, following musl's implementation, which mere used before.
//!
//! - `*` matches any run of bytes and `?` any one byte, neither matching `/`.
//! - `[...]` matches one byte from a set: ranges (`a-z`), negation (`!` or
//!   `^` first), a leading `]` or `-` taken literally, and the classes
//!   `[:alpha:]`, `[:digit:]` and the rest. As in musl, `[.x.]` and `[=x=]`
//!   are accepted but match nothing. A `[` with no closing `]` is literal.
//! - `\` makes the next byte literal.
//! - `/` in the path only matches `/` in the pattern.
//!
//! Matching is by byte, as in the C locale, which mere runs in.

const std = @import("std");

const Token = union(enum) {
    literal: u8,
    star,
    question,
    /// The whole bracket expression, from `[` to its closing `]`.
    bracket: []const u8,
};

const Next = struct { token: Token, len: usize };

fn next(pat: []const u8) Next {
    std.debug.assert(pat.len > 0);
    switch (pat[0]) {
        '\\' => if (pat.len > 1) return .{ .token = .{ .literal = pat[1] }, .len = 2 },
        '*' => return .{ .token = .star, .len = 1 },
        '?' => return .{ .token = .question, .len = 1 },
        '[' => if (bracketEnd(pat)) |end| return .{ .token = .{ .bracket = pat[0 .. end + 1] }, .len = end + 1 },
        else => {},
    }
    return .{ .token = .{ .literal = pat[0] }, .len = 1 };
}

/// The index of the `]` closing the bracket expression at the start of
/// `pat`, or null if it is unterminated.
fn bracketEnd(pat: []const u8) ?usize {
    var k: usize = 1;
    if (k < pat.len and (pat[k] == '^' or pat[k] == '!')) k += 1;
    if (k < pat.len and pat[k] == ']') k += 1;
    while (k < pat.len and pat[k] != ']') : (k += 1) {
        if (k + 1 < pat.len and pat[k] == '[' and isClassDelimiter(pat[k + 1])) {
            const z = pat[k + 1];
            k += 2;
            if (k < pat.len) k += 1;
            while (k < pat.len and (pat[k - 1] != z or pat[k] != ']')) k += 1;
            if (k == pat.len) break;
        }
    }
    return if (k < pat.len) k else null;
}

fn isClassDelimiter(byte: u8) bool {
    return byte == ':' or byte == '.' or byte == '=';
}

/// Whether `byte` is in the set of `bracket`, a whole `[...]` expression.
fn matchBracket(bracket: []const u8, byte: u8) bool {
    const b = bracket;
    var p: usize = 1;
    var inverted = false;
    if (b[p] == '^' or b[p] == '!') {
        inverted = true;
        p += 1;
    }
    if (b[p] == ']') {
        if (byte == ']') return !inverted;
        p += 1;
    } else if (b[p] == '-') {
        if (byte == '-') return !inverted;
        p += 1;
    }
    // The start of a range: the byte before a `-`.
    var range_start = b[p - 1];
    while (p < b.len and b[p] != ']') : (p += 1) {
        if (b[p] == '-' and p + 1 < b.len and b[p + 1] != ']') {
            const range_end = b[p + 1];
            if (range_start <= range_end and byte >= range_start and byte <= range_end) return !inverted;
            // The loop moves on to `range_end`, which is also matched on its own.
            continue;
        }
        if (b[p] == '[' and p + 1 < b.len and isClassDelimiter(b[p + 1])) {
            const z = b[p + 1];
            const name_start = p + 2;
            p += 3;
            while (p < b.len and (b[p - 1] != z or b[p] != ']')) p += 1;
            if (p >= b.len) return false;
            if (z == ':' and classContains(b[name_start .. p - 1], byte)) return !inverted;
            continue;
        }
        range_start = b[p];
        if (byte == b[p]) return !inverted;
    }
    return inverted;
}

fn classContains(name: []const u8, byte: u8) bool {
    const Class = enum { alnum, alpha, blank, cntrl, digit, graph, lower, print, punct, space, upper, xdigit };
    const class = std.meta.stringToEnum(Class, name) orelse return false;
    return switch (class) {
        .alnum => std.ascii.isAlphanumeric(byte),
        .alpha => std.ascii.isAlphabetic(byte),
        .blank => byte == ' ' or byte == '\t',
        .cntrl => std.ascii.isControl(byte),
        .digit => std.ascii.isDigit(byte),
        .graph => byte > ' ' and byte < 0x7f,
        .lower => std.ascii.isLower(byte),
        .print => std.ascii.isPrint(byte),
        .punct => byte > ' ' and byte < 0x7f and !std.ascii.isAlphanumeric(byte),
        .space => std.ascii.isWhitespace(byte),
        .upper => std.ascii.isUpper(byte),
        .xdigit => std.ascii.isHex(byte),
    };
}

/// Match one path component, which holds no `/`, against one pattern component.
fn matchComponent(pat: []const u8, str: []const u8) bool {
    var p: usize = 0;
    var s: usize = 0;
    // Where to resume after the last `*`, and how much of `str` it has taken.
    var star: ?struct { p: usize, s: usize } = null;
    while (s < str.len) {
        if (p < pat.len) {
            const n = next(pat[p..]);
            const matched = switch (n.token) {
                .star => {
                    p += n.len;
                    star = .{ .p = p, .s = s };
                    continue;
                },
                .question => true,
                .literal => |byte| byte == str[s],
                .bracket => |bracket| matchBracket(bracket, str[s]),
            };
            if (matched) {
                p += n.len;
                s += 1;
                continue;
            }
        }
        const resume_at = star orelse return false;
        star = .{ .p = resume_at.p, .s = resume_at.s + 1 };
        p = resume_at.p;
        s = resume_at.s + 1;
    }
    while (p < pat.len) {
        const n = next(pat[p..]);
        if (n.token != .star) return false;
        p += n.len;
    }
    return true;
}

/// Whether `path` matches `pattern`, as fnmatch(pattern, path, FNM_PATHNAME)
/// returns 0.
pub fn match(pattern: []const u8, path: []const u8) bool {
    var pat = pattern;
    var str = path;
    while (true) {
        const str_end = std.mem.indexOfScalar(u8, str, '/') orelse str.len;
        // A `/` token (escaped or not) ends the pattern component; a `/`
        // inside a bracket expression does not.
        var pat_end: usize = 0;
        var separator_len: ?usize = null;
        while (pat_end < pat.len) {
            const n = next(pat[pat_end..]);
            if (n.token == .literal and n.token.literal == '/') {
                separator_len = n.len;
                break;
            }
            pat_end += n.len;
        }
        if ((separator_len != null) != (str_end < str.len)) return false;
        if (!matchComponent(pat[0..pat_end], str[0..str_end])) return false;
        const sep = separator_len orelse return true;
        pat = pat[pat_end + sep ..];
        str = str[str_end + 1 ..];
    }
}

test "fnmatch: patterns recipes use" {
    try std.testing.expect(match("*", "anything"));
    try std.testing.expect(!match("*", "usr/bin"));
    try std.testing.expect(match("usr/lib/lib*.so.*", "usr/lib/libz.so.1.3"));
    try std.testing.expect(!match("usr/lib/lib*.so.*", "usr/lib/libz.so"));
    try std.testing.expect(!match("usr/lib/*.so", "usr/lib/x/libz.so"));
    try std.testing.expect(match("usr/include/*/*unwind*", "usr/include/c++/libunwind.h"));
    try std.testing.expect(match("usr/bin/clang-[0-9]*", "usr/bin/clang-22"));
    try std.testing.expect(!match("usr/bin/clang-[0-9]*", "usr/bin/clang-format"));
    try std.testing.expect(match("usr/bin/py*-config", "usr/bin/python3.12-config"));
    try std.testing.expect(match("lib/ld-musl-*.so.1", "lib/ld-musl-x86_64.so.1"));
}

test "fnmatch: wildcards never match a slash" {
    try std.testing.expect(!match("usr?bin", "usr/bin"));
    try std.testing.expect(!match("usr[/]bin", "usr/bin"));
    try std.testing.expect(!match("usr*", "usr/bin"));
    try std.testing.expect(match("usr/*", "usr/"));
    try std.testing.expect(!match("usr/*", "usr"));
    try std.testing.expect(match("*/*/*", "a/b/c"));
    try std.testing.expect(!match("*/*", "a/b/c"));
}

test "fnmatch: stars backtrack within a component" {
    try std.testing.expect(match("*a*b*c", "xxaxxbxxbxxc"));
    try std.testing.expect(match("a*a*a", "aaa"));
    try std.testing.expect(!match("a*a*a", "aa"));
    try std.testing.expect(match("**", ""));
    try std.testing.expect(match("*.so*", ".so"));
    try std.testing.expect(match("*", ".hidden"));
}

test "fnmatch: bracket expressions" {
    try std.testing.expect(match("[abc]", "b"));
    try std.testing.expect(!match("[!abc]", "b"));
    try std.testing.expect(match("[^abc]", "d"));
    try std.testing.expect(match("[]a]", "]"));
    try std.testing.expect(match("[!]a]", "b"));
    try std.testing.expect(match("[-a]", "-"));
    try std.testing.expect(match("[a-]", "-"));
    try std.testing.expect(match("[a-c-e]", "d"));
    try std.testing.expect(!match("[z-a]", "m"));
    try std.testing.expect(match("[z-a]", "a"));
    try std.testing.expect(match("[[:digit:]]x", "7x"));
    try std.testing.expect(!match("[[:digit:]]x", "ax"));
    try std.testing.expect(match("[![:alpha:]]", "1"));
    try std.testing.expect(!match("[[:nosuchclass:]]", "a"));
    try std.testing.expect(!match("[[.a.]]", "a"));
    try std.testing.expect(!match("[[=a=]]", "a"));
    try std.testing.expect(match("[[:digit:]-]", "-"));
}

test "fnmatch: unterminated brackets and escapes are literal" {
    try std.testing.expect(match("a[b", "a[b"));
    try std.testing.expect(!match("a[b", "ab"));
    try std.testing.expect(match("[", "["));
    try std.testing.expect(match("\\*", "*"));
    try std.testing.expect(!match("\\*", "x"));
    try std.testing.expect(match("a\\[b]", "a[b]"));
    try std.testing.expect(match("x\\", "x\\"));
    try std.testing.expect(match("a\\/b", "a/b"));
}
