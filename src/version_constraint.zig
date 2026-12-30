const std = @import("std");
const version_mod = @import("version.zig");

pub const ConstraintError = error{
    InvalidConstraint,
};

/// `InvalidVersion` is about the package version being matched, not about the
/// constraint.
pub const MatchError = ConstraintError || error{InvalidVersion};

pub const Operator = enum {
    eq,
    ne,
    lt,
    lte,
    gt,
    gte,
};

pub const Requirement = struct {
    name: []const u8,
    constraint_expr: ?[]const u8 = null,
};

const ParsedClause = struct {
    op: Operator,
    /// The operator as written: "=" and "==" mean the same.
    op_text: []const u8,
    version_text: []const u8,
    release: ?u32 = null,
};

pub fn splitRequirementToken(token: []const u8) ConstraintError!Requirement {
    const trimmed = std.mem.trim(u8, token, " \t\r\n");
    if (trimmed.len == 0) return error.InvalidConstraint;

    const op_idx = firstOperatorIndex(trimmed);
    if (op_idx == null) {
        return .{ .name = trimmed, .constraint_expr = null };
    }

    const idx = op_idx.?;
    if (idx == 0) return error.InvalidConstraint;
    const name = std.mem.trim(u8, trimmed[0..idx], " \t\r\n");
    if (name.len == 0) return error.InvalidConstraint;

    const expr = std.mem.trim(u8, trimmed[idx..], " \t\r\n");
    if (expr.len == 0) return error.InvalidConstraint;
    try validateConstraintExpr(expr);

    return .{ .name = name, .constraint_expr = expr };
}

pub fn validateConstraintExpr(expr: []const u8) ConstraintError!void {
    var it = std.mem.splitScalar(u8, expr, ',');
    var count: usize = 0;
    while (it.next()) |part| {
        const trimmed = std.mem.trim(u8, part, " \t\r\n");
        if (trimmed.len == 0) return error.InvalidConstraint;
        _ = try parseClause(trimmed);
        count += 1;
    }
    if (count == 0) return error.InvalidConstraint;
}

pub fn canonicalizeConstraintExpr(allocator: std.mem.Allocator, expr: []const u8) ![]const u8 {
    try validateConstraintExpr(expr);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);

    var it = std.mem.splitScalar(u8, expr, ',');
    var first = true;
    while (it.next()) |part| {
        const trimmed = std.mem.trim(u8, part, " \t\r\n");
        const clause = try parseClause(trimmed);
        if (!first) try out.appendSlice(allocator, ",");
        first = false;
        try out.appendSlice(allocator, clause.op_text);
        try out.appendSlice(allocator, clause.version_text);
    }

    return out.toOwnedSlice(allocator);
}

pub fn matchesConstraintExpr(expr: []const u8, pkg_version: []const u8, pkg_release: u32) MatchError!bool {
    try validateConstraintExpr(expr);
    var it = std.mem.splitScalar(u8, expr, ',');
    while (it.next()) |part| {
        const clause = try parseClause(std.mem.trim(u8, part, " \t\r\n"));
        if (!(try matchesClause(clause, pkg_version, pkg_release))) return false;
    }
    return true;
}

fn firstOperatorIndex(s: []const u8) ?usize {
    for (s, 0..) |ch, i| {
        if (ch == '!' or ch == '<' or ch == '>' or ch == '=') return i;
    }
    return null;
}

fn parseClause(clause: []const u8) ConstraintError!ParsedClause {
    if (clause.len == 0) return error.InvalidConstraint;

    // Longer spellings first, so that ">=" is not read as ">".
    const spellings = [_]struct { []const u8, Operator }{
        .{ ">=", .gte }, .{ "<=", .lte }, .{ "!=", .ne }, .{ "==", .eq },
        .{ "=", .eq },   .{ ">", .gt },   .{ "<", .lt },
    };
    const op_text, const op = for (spellings) |spelling| {
        if (std.mem.startsWith(u8, clause, spelling[0])) break spelling;
    } else .{ "=", .eq };
    const rest = if (std.mem.startsWith(u8, clause, op_text)) clause[op_text.len..] else clause;

    const version_text = std.mem.trim(u8, rest, " \t\r\n");
    if (version_text.len == 0) return error.InvalidConstraint;

    const rel = parseOptionalRelease(version_text);
    _ = version_mod.parseEpoch(stripReleaseSuffix(version_text, rel)) catch |err| switch (err) {
        error.InvalidInput => return error.InvalidConstraint,
    };
    return .{
        .op = op,
        .op_text = op_text,
        .version_text = version_text,
        .release = rel,
    };
}

fn parseOptionalRelease(version_text: []const u8) ?u32 {
    const dash_idx = std.mem.lastIndexOfScalar(u8, version_text, '-') orelse return null;
    if (dash_idx + 1 >= version_text.len) return null;
    const suffix = version_text[dash_idx + 1 ..];
    if (suffix.len == 0) return null;
    for (suffix) |c| {
        if (c < '0' or c > '9') return null;
    }
    return std.fmt.parseInt(u32, suffix, 10) catch |err| switch (err) {
        // No release is this large, so the digits belong to the version.
        error.Overflow => null,
        error.InvalidCharacter => unreachable,
    };
}

fn matchesClause(clause: ParsedClause, pkg_version: []const u8, pkg_release: u32) MatchError!bool {
    const compare_version_text = stripReleaseSuffix(clause.version_text, clause.release);
    const compared = if (clause.release) |rel|
        version_mod.comparePackageVersions(pkg_version, pkg_release, compare_version_text, rel)
    else
        version_mod.compareVersionStrings(pkg_version, compare_version_text);
    const cmp = compared catch |err| switch (err) {
        // parseClause has accepted the clause's own version.
        error.InvalidInput => return error.InvalidVersion,
    };

    return switch (clause.op) {
        .eq => cmp == .equal,
        .ne => cmp != .equal,
        .lt => cmp == .less,
        .lte => cmp == .less or cmp == .equal,
        .gt => cmp == .greater,
        .gte => cmp == .greater or cmp == .equal,
    };
}

fn stripReleaseSuffix(version_text: []const u8, release: ?u32) []const u8 {
    _ = release orelse return version_text;
    const dash_idx = std.mem.lastIndexOfScalar(u8, version_text, '-') orelse return version_text;
    if (dash_idx == 0) return version_text;
    return version_text[0..dash_idx];
}

test "splitRequirementToken supports name and expression" {
    const req = try splitRequirementToken("foo>=1.2,<2.0");
    try std.testing.expectEqualStrings("foo", req.name);
    try std.testing.expect(req.constraint_expr != null);
    try std.testing.expectEqualStrings(">=1.2,<2.0", req.constraint_expr.?);
}

test "canonicalize constraint strips whitespace and normalizes operators" {
    const expr = try canonicalizeConstraintExpr(std.testing.allocator, " >=1.2 , < 2.0 ");
    defer std.testing.allocator.free(expr);
    try std.testing.expectEqualStrings(">=1.2,<2.0", expr);
}

test "matchesConstraintExpr supports release-aware and version-only clauses" {
    try std.testing.expect(try matchesConstraintExpr("=1.2.3", "1.2.3", 5));
    try std.testing.expect(!(try matchesConstraintExpr("=1.2.3-6", "1.2.3", 5)));
    try std.testing.expect(try matchesConstraintExpr("=1.2.3-5", "1.2.3", 5));
    try std.testing.expect(try matchesConstraintExpr(">=1.2,<2.0", "1.5.0", 1));
}

test "validateConstraintExpr rejects invalid epoch syntax in clause version" {
    try std.testing.expectError(error.InvalidConstraint, validateConstraintExpr(">=abc:1.0"));
    try std.testing.expectError(error.InvalidConstraint, validateConstraintExpr("=:1.0"));
}

test "a malformed package version is not reported as a malformed constraint" {
    try std.testing.expectError(error.InvalidVersion, matchesConstraintExpr(">=1.0", "abc:1.0", 1));
    try std.testing.expectError(error.InvalidVersion, matchesConstraintExpr("=1.0-2", "abc:1.0", 1));
    try std.testing.expectError(error.InvalidConstraint, matchesConstraintExpr(">=abc:1.0", "1.0", 1));
}

test "an exact pin names a version with an epoch" {
    try std.testing.expect(try matchesConstraintExpr("==1:2.0", "1:2.0", 3));
    try std.testing.expect(try matchesConstraintExpr("==1:2.0-3", "1:2.0", 3));
    try std.testing.expect(!(try matchesConstraintExpr("==1:2.0", "2.0", 3)));

    // It is recorded the way it was written.
    const expr = try canonicalizeConstraintExpr(std.testing.allocator, " == 1:2.0 ");
    defer std.testing.allocator.free(expr);
    try std.testing.expectEqualStrings("==1:2.0", expr);
}
