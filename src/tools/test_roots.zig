//! Checks that `zig build test -Dtest-filter=...` can reach every test.
//!
//! With a filter, Zig compiles only the matching tests, and finds them only in
//! files and containers that something compiled refers to. A test elsewhere is
//! silently not run. So every file with tests must be listed in the unnamed
//! test block of all_tests.zig, or of cli/commands_test.zig for files below
//! cli/, unless build.zig runs the file as a test root of its own; and tests
//! must be declared at file scope, not inside a struct.
//!
//! Usage: test_roots <src-dir> <own-root>...
//!   <own-root> is the path below <src-dir> of a file that is its own test root

const std = @import("std");
const Ast = std.zig.Ast;

const library_root = "all_tests.zig";
const cli_dir = "cli/";
const cli_root = "cli/commands_test.zig";

const Tests = struct {
    at_file_scope: usize = 0,
    nested: usize = 0,
    /// Line of the first nested test, or 0.
    first_nested_line: usize = 0,
};

fn findTests(gpa: std.mem.Allocator, source: [:0]const u8) !Tests {
    var tree = try Ast.parse(gpa, source, .{});
    defer tree.deinit(gpa);
    if (tree.errors.len > 0) return error.ParseFailed;

    var found: Tests = .{};
    for (tree.rootDecls()) |node| {
        if (tree.nodeTag(node) == .test_decl) found.at_file_scope += 1;
    }
    for (0..tree.nodes.len) |i| {
        const node: Ast.Node.Index = @fromBackingInt(@intCast(i));
        if (tree.nodeTag(node) != .test_decl) continue;
        if (std.mem.indexOfScalar(Ast.Node.Index, tree.rootDecls(), node) != null) continue;
        found.nested += 1;
        const line = tree.tokenLocation(0, tree.nodeMainToken(node)).line + 1;
        if (found.first_nested_line == 0 or line < found.first_nested_line) found.first_nested_line = line;
    }
    return found;
}

/// Whether `root_source` has the line `_ = @import("<name>");`.
fn isListed(root_source: []const u8, name: []const u8) bool {
    var lines = std.mem.splitScalar(u8, root_source, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        const rest = std.mem.cutPrefix(u8, line, "_ = @import(\"") orelse continue;
        const listed = std.mem.cutSuffix(u8, rest, "\");") orelse continue;
        if (std.mem.eql(u8, listed, name)) return true;
    }
    return false;
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 2) {
        std.debug.print("error: usage: test_roots <src-dir> <own-root>...\n", .{});
        std.process.exit(2);
    }
    const src_path = args[1];
    const own_roots = args[2..];

    var src = try std.Io.Dir.cwd().openDir(io, src_path, .{ .iterate = true });
    defer src.close(io);
    const library_source = try src.readFileAlloc(io, library_root, gpa, .limited(64 << 20));
    defer gpa.free(library_source);
    const cli_source = try src.readFileAlloc(io, cli_root, gpa, .limited(64 << 20));
    defer gpa.free(cli_source);

    var problems: usize = 0;
    var walker = try src.walk(gpa);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.path, ".zig")) continue;
        const source = try src.readFileAllocOptions(io, entry.path, gpa, .limited(64 << 20), .of(u8), 0);
        defer gpa.free(source);
        const tests = findTests(gpa, source) catch |err| {
            std.debug.print("error: {s}/{s}: cannot parse: {s}\n", .{ src_path, entry.path, @errorName(err) });
            return err;
        };
        if (tests.nested > 0) {
            problems += 1;
            std.debug.print("error: {s}/{s}:{d}: test inside a container; -Dtest-filter cannot reach it, so move it to file scope\n", .{ src_path, entry.path, tests.first_nested_line });
        }
        if (tests.at_file_scope == 0 or std.mem.eql(u8, entry.path, library_root)) continue;
        const own_root = for (own_roots) |own_root| {
            if (std.mem.eql(u8, entry.path, own_root)) break true;
        } else false;
        if (own_root) continue;
        const cli_name = std.mem.cutPrefix(u8, entry.path, cli_dir);
        if (isListed(if (cli_name != null) cli_source else library_source, cli_name orelse entry.path)) continue;
        problems += 1;
        std.debug.print("error: {s}/{s}: has tests but is not listed in {s}/{s}\n", .{ src_path, entry.path, src_path, if (cli_name != null) cli_root else library_root });
    }
    if (problems > 0) std.process.exit(1);
}

test "findTests tells file scope from nested, however a test is named" {
    const found = try findTests(std.testing.allocator,
        \\test "named" {}
        \\test {}
        \\test S {}
        \\const text = "test \"not one\" {}";
        \\const S = struct {
        \\    test "inside" {}
        \\    const T = struct {
        \\        test {}
        \\    };
        \\};
    );
    try std.testing.expectEqual(Tests{ .at_file_scope = 3, .nested = 2, .first_nested_line = 6 }, found);
}

test "isListed wants the whole import line" {
    const root =
        \\test {
        \\    _ = @import("a/b.zig");
        \\    // _ = @import("off.zig");
        \\}
    ;
    try std.testing.expect(isListed(root, "a/b.zig"));
    try std.testing.expect(!isListed(root, "b.zig"));
    try std.testing.expect(!isListed(root, "off.zig"));
}
