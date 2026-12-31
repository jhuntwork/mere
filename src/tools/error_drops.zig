//! Finds the places where non-test code drops an error or replaces it with
//! another, and fails if there are any.
//!
//! A dropped error looks the same as a handled one: `catch {}` after cleanup
//! that cannot matter reads exactly like `catch {}` after a write that did.
//! So does `catch return error.X`, which throws away the error and the record
//! explaining it. The patterns looked for are:
//!
//! - `catch {}`
//! - `catch null`, `catch return;`, `catch continue`, and `catch break`
//!   without a value (`catch break :blk false` is a value, like `catch false`)
//! - `catch return error.X` (or `SomeError.X`), except `OutOfMemory`
//!
//! The same after the `else |err|` of an `if` or a `while`, which is another
//! way to write a `catch`.
//!
//! The payload (`catch |err|`) does not matter, and neither do braces around
//! a single statement: what counts is what the handler does. Code inside
//! `test` blocks, in `*_test.zig` and `test_helpers.zig` files and in the
//! `test` directory is not looked at.
//!
//! The approved replacements are `Context.ignore`, which says why an error
//! does not matter and shows it under `--verbose`, `Context.valueOrIgnore`,
//! which does the same and gives the value if there is one, and
//! `Context.remap`, which keeps the lower layer's record for the new error.
//!
//! Where there is no Context to use, because the code is what reports errors,
//! a comment directly above the line says why the error may be dropped:
//!
//!     // error-drop: <why>
//!
//! One that excuses nothing is an error too, so none outlives its reason.
//!
//! Usage: error_drops <src-dir>

const std = @import("std");
const Ast = std.zig.Ast;

pub const Kind = enum {
    empty_block,
    null_value,
    bare_return,
    @"continue",
    @"break",
    replaced_error,
    /// Not a dropped error, but a reason that is empty or excuses none.
    unused_reason,

    pub fn describe(kind: Kind) []const u8 {
        return switch (kind) {
            .empty_block => "{}",
            .null_value => "null",
            .bare_return => "return;",
            .@"continue" => "continue",
            .@"break" => "break",
            .replaced_error => "return <another error>",
            .unused_reason => "an error-drop reason that is empty or excuses nothing",
        };
    }
};

pub const Site = struct {
    line: usize,
    kind: Kind,
    /// What comes before the handler, for the message.
    clause: []const u8 = "",
};

/// The code that runs when an expression gives an error.
const Handler = struct {
    clause: []const u8,
    token: Ast.TokenIndex,
    body: Ast.Node.Index,

    /// The handler `node` has, if it is one of the expressions with one.
    fn of(tree: *const Ast, node: Ast.Node.Index) ?Handler {
        if (tree.nodeTag(node) == .@"catch") {
            return .{ .clause = "catch ", .token = tree.nodeMainToken(node), .body = tree.nodeData(node).node_and_node[1] };
        }
        const error_token, const body = if (tree.fullIf(node)) |full|
            .{ full.error_token, full.ast.else_expr }
        else if (tree.fullWhile(node)) |full|
            .{ full.error_token, full.ast.else_expr }
        else
            return null;
        return .{ .clause = "else |err| ", .token = error_token orelse return null, .body = body.unwrap() orelse return null };
    }
};

/// The error-dropping sites in `source`, outside `test` blocks, that no reason
/// excuses, and the reasons that excuse none, in the order of their lines.
pub fn findSites(gpa: std.mem.Allocator, source: [:0]const u8) ![]Site {
    var tree = try Ast.parse(gpa, source, .{});
    defer tree.deinit(gpa);
    if (tree.errors.len > 0) return error.ParseFailed;

    var lines: std.ArrayList([]const u8) = .empty;
    defer lines.deinit(gpa);
    var split = std.mem.splitScalar(u8, source, '\n');
    while (split.next()) |line| try lines.append(gpa, std.mem.trim(u8, line, " \t\r"));

    // Lines of test blocks, wherever they are declared.
    const in_test = try gpa.alloc(bool, lines.items.len);
    defer gpa.free(in_test);
    @memset(in_test, false);
    for (0..tree.nodes.len) |i| {
        const node: Ast.Node.Index = @fromBackingInt(@intCast(i));
        if (tree.nodeTag(node) != .test_decl) continue;
        const first = tree.tokenLocation(0, tree.firstToken(node)).line;
        const last = tree.tokenLocation(0, tree.lastToken(node)).line;
        @memset(in_test[first .. last + 1], true);
    }

    const used = try gpa.alloc(bool, lines.items.len);
    defer gpa.free(used);
    @memset(used, false);

    var sites: std.ArrayList(Site) = .empty;
    errdefer sites.deinit(gpa);
    for (0..tree.nodes.len) |i| {
        const node: Ast.Node.Index = @fromBackingInt(@intCast(i));
        const handler = Handler.of(&tree, node) orelse continue;
        const line = tree.tokenLocation(0, handler.token).line;
        if (in_test[line]) continue;
        const kind = classify(&tree, handler.body) orelse continue;
        if (reasonAbove(lines.items, line)) |reason| {
            used[reason] = true;
        } else {
            try sites.append(gpa, .{ .line = line + 1, .kind = kind, .clause = handler.clause });
        }
    }
    for (lines.items, in_test, used, 1..) |line, tested, excuses, number| {
        if (!tested and !excuses and std.mem.startsWith(u8, line, reason_prefix)) {
            try sites.append(gpa, .{ .line = number, .kind = .unused_reason });
        }
    }
    std.mem.sort(Site, sites.items, {}, struct {
        fn lessThan(_: void, a: Site, b: Site) bool {
            return a.line < b.line;
        }
    }.lessThan);
    return sites.toOwnedSlice(gpa);
}

const reason_prefix = "// error-drop:";

/// The line in the comment directly above `line` that says why an error may be
/// dropped there. `lines` are trimmed.
fn reasonAbove(lines: []const []const u8, line: usize) ?usize {
    var above = line;
    while (above > 0 and std.mem.startsWith(u8, lines[above - 1], "//")) {
        above -= 1;
        const reason = std.mem.cutPrefix(u8, lines[above], reason_prefix) orelse continue;
        return if (std.mem.trim(u8, reason, " \t").len > 0) above else null;
    }
    return null;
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
    if (std.mem.startsWith(u8, path, "test/")) return true;
    return std.mem.endsWith(u8, name, "_test.zig") or std.mem.eql(u8, name, "test_helpers.zig");
}

/// Print each site under `src_path`, and return how many there are. Each line
/// starts with "error: ", as build-step failures do, so whoever reads the build
/// output can find it among the rest.
fn reportTree(gpa: std.mem.Allocator, io: std.Io, src_path: []const u8) !usize {
    var total: usize = 0;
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
        for (sites) |site| std.debug.print("error: {s}/{s}:{d}: {s}{s}\n", .{ src_path, entry.path, site.line, site.clause, site.kind.describe() });
        total += sites.len;
    }
    return total;
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 2) {
        std.debug.print("error: usage: error_drops <src-dir>\n", .{});
        std.process.exit(2);
    }
    if (try reportTree(init.gpa, init.io, args[1]) == 0) return;
    std.debug.print(
        \\
        \\A dropped error needs Context.ignore (it does not matter, and why),
        \\Context.valueOrIgnore (the same, to go on with a value if there is one)
        \\or Context.remap (a deliberate change of error that keeps the record).
        \\See src/tools/error_drops.zig for code that has no Context.
        \\
    , .{});
    std.process.exit(1);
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

test "findSites accepts a site with a reason above it" {
    try expectKinds(
        \\fn f() void {
        \\    // error-drop: stderr is where this would be said.
        \\    a() catch {};
        \\    // Some words about it.
        \\    // error-drop: a reason that goes on
        \\    // for more than one line.
        \\    b() catch {};
        \\    c() catch {};
        \\}
    , &.{.empty_block});
}

test "findSites refuses a reason that is empty, or that excuses nothing" {
    try expectKinds(
        \\fn f() !void {
        \\    // error-drop:
        \\    a() catch {};
        \\    // error-drop: not next to it.
        \\
        \\    b() catch {};
        \\    // error-drop: nothing is dropped here.
        \\    try c();
        \\}
        \\test "whatever a test does is fine" {
        \\    // error-drop: as is this.
        \\    a();
        \\}
    , &.{ .unused_reason, .empty_block, .unused_reason, .empty_block, .unused_reason });
}

test "findSites looks at the else of an if and a while that take an error" {
    try expectKinds(
        \\fn f() !void {
        \\    if (a()) |x| { use(x); } else |_| {}
        \\    const y = if (b()) |x| x else |_| null;
        \\    if (c()) |_| return else |_| {
        \\        // Not there.
        \\    }
        \\    if (d()) |_| {} else |err| return error.FileSystem;
        \\    while (e()) |x| { use(x); } else |_| {}
        \\    // error-drop: a reason works here too.
        \\    if (g()) |x| { use(x); } else |_| {}
        \\}
    , &.{ .empty_block, .null_value, .empty_block, .replaced_error, .empty_block });
}

test "findSites leaves an else that handles its error, or takes none, alone" {
    try expectKinds(
        \\fn f() !void {
        \\    if (a()) |x| { use(x); } else |err| return err;
        \\    if (b()) |_| return true else |err| if (err != error.FileNotFound) return err;
        \\    if (c()) |_| {} else |err| switch (err) { error.FileNotFound => {}, else => return err }
        \\    if (d) |x| { use(x); } else {}
        \\    while (e()) |x| { use(x); } else return;
        \\}
    , &.{});
}

test "isTestFile knows files whose every line is test support" {
    for ([_][]const u8{ "cli/commands_test.zig", "test_helpers.zig", "test/namespace_test_shell.zig" }) |path| try std.testing.expect(isTestFile(path));
    for ([_][]const u8{ "store.zig", "latest/store.zig", "contest/a.zig" }) |path| try std.testing.expect(!isTestFile(path));
}
