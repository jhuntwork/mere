//! Counts the places where non-test code drops an error or replaces it with
//! another, and holds each file to a baseline that may only go down.
//!
//! A dropped error looks the same as a handled one: `catch {}` after cleanup
//! that cannot matter reads exactly like `catch {}` after a write that did.
//! So does `catch return error.X`, which throws away the error and the record
//! explaining it. The patterns counted are:
//!
//! - `catch {}`
//! - `catch null`, `catch return;`, `catch continue`, and `catch break`
//!   without a value (`catch break :blk false` is a value, like `catch false`)
//! - `catch return error.X` (or `SomeError.X`), except `OutOfMemory`
//!
//! The payload (`catch |err|`) does not matter, and neither do braces around
//! a single statement: what counts is what the handler does. Code inside `test` blocks and in `*_test.zig` and
//! `test_helpers.zig` files is not counted.
//!
//! The approved replacements are `Context.ignore`, which says why an error
//! does not matter and shows it under `--verbose`, and `Context.remap`, which
//! keeps the lower layer's record for the new error.
//!
//! Usage:
//!   error_drops check  <src-dir> <baseline>  fail if any file is over, or under
//!   error_drops update <src-dir> <baseline>  rewrite the baseline
//!   error_drops list   <src-dir>             print each site

const std = @import("std");
const Ast = std.zig.Ast;

pub const Kind = enum {
    empty_block,
    null_value,
    bare_return,
    @"continue",
    @"break",
    replaced_error,

    pub fn describe(kind: Kind) []const u8 {
        return switch (kind) {
            .empty_block => "catch {}",
            .null_value => "catch null",
            .bare_return => "catch return;",
            .@"continue" => "catch continue",
            .@"break" => "catch break",
            .replaced_error => "catch return <another error>",
        };
    }
};

pub const Site = struct {
    line: usize,
    kind: Kind,
};

/// The error-dropping sites in `source`, outside `test` blocks.
pub fn findSites(gpa: std.mem.Allocator, source: [:0]const u8) ![]Site {
    var tree = try Ast.parse(gpa, source, .{});
    defer tree.deinit(gpa);
    if (tree.errors.len > 0) return error.ParseFailed;

    // Token ranges of test blocks, wherever they are declared.
    var tests: std.ArrayList([2]Ast.TokenIndex) = .empty;
    defer tests.deinit(gpa);
    for (0..tree.nodes.len) |i| {
        const node: Ast.Node.Index = @fromBackingInt(@intCast(i));
        if (tree.nodeTag(node) == .test_decl) {
            try tests.append(gpa, .{ tree.firstToken(node), tree.lastToken(node) });
        }
    }

    var sites: std.ArrayList(Site) = .empty;
    errdefer sites.deinit(gpa);
    nodes: for (0..tree.nodes.len) |i| {
        const node: Ast.Node.Index = @fromBackingInt(@intCast(i));
        if (tree.nodeTag(node) != .@"catch") continue;
        const catch_token = tree.nodeMainToken(node);
        for (tests.items) |range| {
            if (catch_token >= range[0] and catch_token <= range[1]) continue :nodes;
        }
        const handler = tree.nodeData(node).node_and_node[1];
        const kind = classify(&tree, handler) orelse continue;
        const location = tree.tokenLocation(0, catch_token);
        try sites.append(gpa, .{ .line = location.line + 1, .kind = kind });
    }
    return sites.toOwnedSlice(gpa);
}

fn classify(tree: *const Ast, handler: Ast.Node.Index) ?Kind {
    return switch (tree.nodeTag(handler)) {
        .block_two, .block_two_semicolon => blk: {
            const first, const second = tree.nodeData(handler).opt_node_and_opt_node;
            const statement = first.unwrap() orelse break :blk .empty_block;
            // A block of one statement does what the statement does.
            break :blk if (second == .none) classify(tree, statement) else null;
        },
        .identifier => if (std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(handler)), "null")) .null_value else null,
        .@"continue" => .@"continue",
        // `break :blk value` turns the error into a value, like `catch false`.
        .@"break" => if (tree.nodeData(handler).opt_token_and_opt_node[1] == .none) .@"break" else null,
        .@"return" => blk: {
            const value = tree.nodeData(handler).opt_node.unwrap() orelse break :blk .bare_return;
            const name = errorName(tree, value) orelse break :blk null;
            break :blk if (std.mem.eql(u8, name, "OutOfMemory")) null else .replaced_error;
        },
        else => null,
    };
}

/// `X` in `error.X`, or in `SomeError.X` when the container's name ends in
/// "Error"; null for any other expression.
fn errorName(tree: *const Ast, node: Ast.Node.Index) ?[]const u8 {
    switch (tree.nodeTag(node)) {
        .error_value => return tree.tokenSlice(tree.nodeMainToken(node) + 2),
        .field_access => {
            const container, const field = tree.nodeData(node).node_and_token;
            if (tree.nodeTag(container) != .identifier) return null;
            const container_name = tree.tokenSlice(tree.nodeMainToken(container));
            if (!std.mem.endsWith(u8, container_name, "Error")) return null;
            return tree.tokenSlice(field);
        },
        else => return null,
    }
}

/// Files whose every line is test support.
fn isTestFile(path: []const u8) bool {
    const name = std.fs.path.basename(path);
    return std.mem.endsWith(u8, name, "_test.zig") or std.mem.eql(u8, name, "test_helpers.zig");
}

const Counts = std.StringArrayHashMapUnmanaged(usize);

/// Per-file site counts under `src_path`, files with none left out, sorted by path.
fn countTree(gpa: std.mem.Allocator, io: std.Io, src_path: []const u8) !Counts {
    var counts: Counts = .empty;
    errdefer counts.deinit(gpa);
    var dir = try std.Io.Dir.cwd().openDir(io, src_path, .{ .iterate = true });
    defer dir.close(io);
    var walker = try dir.walk(gpa);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.path, ".zig")) continue;
        if (isTestFile(entry.path)) continue;
        const source = try dir.readFileAllocOptions(io, entry.path, gpa, .limited(64 << 20), .of(u8), 0);
        defer gpa.free(source);
        const sites = findSites(gpa, source) catch |err| {
            std.debug.print("error: {s}/{s}: cannot parse: {s}\n", .{ src_path, entry.path, @errorName(err) });
            return err;
        };
        defer gpa.free(sites);
        if (sites.len == 0) continue;
        try counts.put(gpa, try gpa.dupe(u8, entry.path), sites.len);
    }
    const SortContext = struct {
        keys: []const []const u8,
        pub fn lessThan(ctx: @This(), a: usize, b: usize) bool {
            return std.mem.lessThan(u8, ctx.keys[a], ctx.keys[b]);
        }
    };
    counts.sort(SortContext{ .keys = counts.keys() });
    return counts;
}

fn freeCounts(gpa: std.mem.Allocator, counts: *Counts) void {
    for (counts.keys()) |key| gpa.free(key);
    counts.deinit(gpa);
}

/// Parse "<count> <path>" lines; '#' starts a comment.
fn parseBaseline(gpa: std.mem.Allocator, text: []const u8) !Counts {
    var counts: Counts = .empty;
    errdefer freeCounts(gpa, &counts);
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        const space = std.mem.indexOfScalar(u8, line, ' ') orelse return error.InvalidBaseline;
        const count = std.fmt.parseInt(usize, line[0..space], 10) catch return error.InvalidBaseline;
        try counts.put(gpa, try gpa.dupe(u8, std.mem.trim(u8, line[space..], " ")), count);
    }
    return counts;
}

const baseline_header =
    \\# Error-dropping sites per file, outside tests: catch {}, catch null,
    \\# catch return;, catch continue, catch break, and catch return error.X
    \\# other than OutOfMemory. See src/tools/error_drops.zig.
    \\#
    \\# A count may only go down. After removing sites, run
    \\#   zig build update-error-drops
    \\
;

fn writeBaseline(io: std.Io, path: []const u8, counts: *const Counts) !void {
    var buf: [4096]u8 = undefined;
    var file = try std.Io.Dir.cwd().createFile(io, path, .{});
    defer file.close(io);
    var writer = file.writer(io, &buf);
    const w = &writer.interface;
    try w.writeAll(baseline_header);
    for (counts.keys(), counts.values()) |key, value| try w.print("{d} {s}\n", .{ value, key });
    try w.flush();
}

/// How many files have more error-dropping sites than the baseline allows,
/// and how many have fewer than it records.
const Differences = struct {
    over: usize = 0,
    under: usize = 0,
};

/// Compare current counts with the baseline, printing what to do about each
/// file that differs. Each line starts with "error: ", as build-step failures
/// do, so whoever reads the build output can find it among the rest.
fn compare(current: *const Counts, baseline: *const Counts, src_path: []const u8, report: bool) Differences {
    var differences: Differences = .{};
    for (current.keys(), current.values()) |key, value| {
        const allowed = baseline.get(key) orelse 0;
        if (value > allowed) {
            differences.over += 1;
            if (report) std.debug.print("error: {s}/{s}: {d} error-dropping sites, baseline allows {d}\n", .{ src_path, key, value, allowed });
        }
    }
    for (baseline.keys(), baseline.values()) |key, allowed| {
        const value = current.get(key) orelse 0;
        if (value < allowed) {
            differences.under += 1;
            if (report) std.debug.print("error: {s}/{s}: {d} error-dropping sites, down from {d}; lock it in with 'zig build update-error-drops'\n", .{ src_path, key, value, allowed });
        }
    }
    return differences;
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 3) return usage();
    const mode = args[1];
    const src_path = args[2];

    if (std.mem.eql(u8, mode, "list")) {
        var counts = try countTree(gpa, io, src_path);
        defer freeCounts(gpa, &counts);
        for (counts.keys()) |key| {
            const file_path = try std.fs.path.join(gpa, &.{ src_path, key });
            defer gpa.free(file_path);
            const source = try std.Io.Dir.cwd().readFileAllocOptions(io, file_path, gpa, .limited(64 << 20), .of(u8), 0);
            defer gpa.free(source);
            const sites = try findSites(gpa, source);
            defer gpa.free(sites);
            for (sites) |site| std.debug.print("{s}:{d}: {s}\n", .{ file_path, site.line, site.kind.describe() });
        }
        return;
    }

    if (args.len < 4) return usage();
    const baseline_path = args[3];
    var current = try countTree(gpa, io, src_path);
    defer freeCounts(gpa, &current);

    if (std.mem.eql(u8, mode, "update")) {
        try writeBaseline(io, baseline_path, &current);
        return;
    }
    if (!std.mem.eql(u8, mode, "check")) return usage();

    const text = try std.Io.Dir.cwd().readFileAlloc(io, baseline_path, gpa, .limited(1 << 20));
    defer gpa.free(text);
    var baseline = try parseBaseline(gpa, text);
    defer freeCounts(gpa, &baseline);
    const differences = compare(&current, &baseline, src_path, true);
    if (differences.over > 0) {
        std.debug.print(
            \\
            \\New sites need Context.ignore (an error that does not matter, and why)
            \\or Context.remap (a deliberate change of error that keeps the record).
            \\'zig build error-drops' lists every site.
            \\
        , .{});
    }
    if (differences.over + differences.under > 0) std.process.exit(1);
}

fn usage() void {
    std.debug.print("error: usage: error_drops check|update <src-dir> <baseline>\n       error_drops list <src-dir>\n", .{});
    std.process.exit(2);
}

fn expectKinds(source: [:0]const u8, expected: []const Kind) !void {
    const sites = try findSites(std.testing.allocator, source);
    defer std.testing.allocator.free(sites);
    try std.testing.expectEqual(expected.len, sites.len);
    for (expected, sites) |kind, site| try std.testing.expectEqual(kind, site.kind);
}

test "findSites flags each dropping pattern, whatever the payload" {
    try expectKinds(
        \\fn f() !void {
        \\    a() catch {};
        \\    const x = b() catch null;
        \\    c() catch |err| return;
        \\    for (xs) |y| { d(y) catch continue; e(y) catch break; }
        \\    g() catch return error.FileSystem;
        \\    h() catch |err| return MereError.InvalidInput;
        \\}
    , &.{ .empty_block, .null_value, .bare_return, .@"continue", .@"break", .replaced_error, .replaced_error });
}

test "findSites looks inside a block of one statement" {
    try expectKinds(
        \\fn f() !void {
        \\    a() catch {
        \\        return error.FileSystem;
        \\    };
        \\    b() catch |err| {
        \\        // Said, but not to the user.
        \\        return MereError.InvalidInput;
        \\    };
        \\    c() catch { return; };
        \\    for (xs) |y| { d(y) catch { continue; }; e(y) catch { break; }; }
        \\}
    , &.{ .replaced_error, .replaced_error, .bare_return, .@"continue", .@"break" });
}

test "findSites leaves handled errors, OutOfMemory and tests alone" {
    try expectKinds(
        \\fn f() !void {
        \\    a() catch |err| return err;
        \\    b() catch return error.OutOfMemory;
        \\    c() catch |err| return ctx.remap(err, error.FileSystem);
        \\    d() catch |err| { log(err); };
        \\    const x = e() catch 0;
        \\    g() catch unreachable;
        \\    h() catch return SomeType.value;
        \\    i() catch { return error.OutOfMemory; };
        \\    j() catch |err| { return err; };
        \\    k() catch |err| { return ctx.remap(err, error.FileSystem); };
        \\    l() catch |err| { ctx.debug("{}", .{err}); return error.FileSystem; };
        \\}
        \\test "dropping is fine here" {
        \\    a() catch {};
        \\}
    , &.{});
}

test "findSites reports the line of the catch" {
    const sites = try findSites(std.testing.allocator,
        \\fn f() void {
        \\
        \\    a() catch {};
        \\}
    );
    defer std.testing.allocator.free(sites);
    try std.testing.expectEqual(@as(usize, 3), sites[0].line);
}

test "parseBaseline reads counts and skips comments" {
    var counts = try parseBaseline(std.testing.allocator, "# header\n\n3 a.zig\n12 cli/b.zig\n");
    defer freeCounts(std.testing.allocator, &counts);
    try std.testing.expectEqual(@as(usize, 3), counts.get("a.zig").?);
    try std.testing.expectEqual(@as(usize, 12), counts.get("cli/b.zig").?);
    try std.testing.expectError(error.InvalidBaseline, parseBaseline(std.testing.allocator, "x a.zig\n"));
}

test "compare fails a file over its baseline and one under it" {
    const gpa = std.testing.allocator;
    var baseline = try parseBaseline(gpa, "2 a.zig\n2 b.zig\n");
    defer freeCounts(gpa, &baseline);
    var same = try parseBaseline(gpa, "2 a.zig\n2 b.zig\n");
    defer freeCounts(gpa, &same);
    try std.testing.expectEqual(Differences{}, compare(&same, &baseline, "src", false));
    var changed = try parseBaseline(gpa, "3 a.zig\n1 b.zig\n1 new.zig\n");
    defer freeCounts(gpa, &changed);
    try std.testing.expectEqual(Differences{ .over = 2, .under = 1 }, compare(&changed, &baseline, "src", false));
}
