//! Machine-readable description of mere's command surface.
//!
//! A consumer with no continuity of memory has to learn the interface at
//! runtime rather than rely on being told about it out of band, and being told
//! is exactly what goes stale (see "Current conformance" in the spec's
//! Consumers and the Interface Contract). Everything emitted here is already
//! declared in `CommandMeta`, `types.Flag`, the `--json` view types and the
//! error codes; this walks them and writes them out.
//!
//! JSON rather than KDL, even though KDL is what mere reads: mere has a KDL
//! parser and no KDL writer, and this output exists to be parsed by arbitrary
//! other tools rather than edited by hand.
//!
//! Output ordering is sorted, not hash order, so that two runs against the same
//! binary produce byte-identical output and a consumer diffing it sees only real
//! changes.

const std = @import("std");
const types = @import("types.zig");
const command = @import("command.zig");
const payload = @import("payload.zig");
const mere = @import("mere");

/// Bump when the shape of this document changes in a way that would break a
/// consumer parsing it. Additive fields do not require a bump.
pub const SCHEMA_VERSION: u32 = 1;

// This file writes fields one at a time, so a field added to Flag, Arg,
// Example or CommandMeta would be silently left out of the document - the one way describe
// can drift from the real interface, since commands and flags themselves are
// read straight from the registered tree.
//
// These lists close that gap: adding a field to any of them breaks the
// build here until someone either emits it or records that it is internal.
const emitted_flag_fields = [_][]const u8{
    "name", "short", "description", "flag_type", "value_name", "value_optional", "required", "default_value",
};
const emitted_arg_fields = [_][]const u8{ "name", "description", "required" };
const emitted_example_fields = [_][]const u8{ "command", "description" };
const emitted_command_fields = [_][]const u8{ "name", "description", "args", "flags", "group", "result", "examples" };
// Read by describe but deliberately absent from the output: `hidden` selects
// what to emit, and `order` only affects how help lays commands out.
const internal_command_fields = [_][]const u8{ "hidden", "order" };

comptime {
    assertAllFieldsAccountedFor(types.Flag, &emitted_flag_fields, &.{});
    assertAllFieldsAccountedFor(types.Arg, &emitted_arg_fields, &.{});
    assertAllFieldsAccountedFor(types.Example, &emitted_example_fields, &.{});
    assertAllFieldsAccountedFor(command.CommandMeta, &emitted_command_fields, &internal_command_fields);
}

fn assertAllFieldsAccountedFor(
    comptime T: type,
    comptime emitted: []const []const u8,
    comptime internal: []const []const u8,
) void {
    outer: for (@typeInfo(T).@"struct".field_names) |field_name| {
        for (emitted) |name| if (std.mem.eql(u8, field_name, name)) continue :outer;
        for (internal) |name| if (std.mem.eql(u8, field_name, name)) continue :outer;
        @compileError("`" ++ @typeName(T) ++ "." ++ field_name ++
            "` is neither emitted by `mere describe` nor listed as internal. Add it to the" ++
            " output and to `emitted_*_fields`, or to `internal_command_fields` if it should" ++
            " not be described.");
    }
}

/// Stated explicitly rather than inferred: writeCommand and writeSubcommands
/// are mutually recursive, and inferred error sets cannot resolve a cycle.
pub const DescribeError = std.Io.Writer.Error || error{OutOfMemory};

/// The surface being described. Held module-level and set once during CLI
/// setup, following the same pattern as `path.setRuntimeIo`: a command handler
/// receives only a context and parsed arguments, so it has no other route to
/// the command tree it needs to walk. Registering `describe` as an ordinary
/// command rather than intercepting it earlier is what makes it appear in
/// `--help` and in its own output - a self-description command nobody can
/// discover is not much use.
const Surface = struct {
    program_name: []const u8,
    global_flags: []const types.Flag,
    root: *const command.Command,
};

var surface: ?Surface = null;

pub fn setSurface(program_name: []const u8, global_flags: []const types.Flag, root: *const command.Command) void {
    surface = .{ .program_name = program_name, .global_flags = global_flags, .root = root };
}

/// Forget the surface, for a test whose command tree is about to be freed.
pub fn clearSurface() void {
    surface = null;
}

const describe_meta = command.CommandMeta{
    .group = "Introspection",
    .order = 200,
    .name = "describe",
    .description = "Print a machine-readable description of the command surface",
    .result = .surface,
    .examples = &[_]types.Example{
        .{ .command = "mere describe", .description = "Write the description of every command, result and error code" },
    },
};

fn handleDescribe(ctx: *mere.Context, args: *const types.ParsedArgs) mere.errors.MereError!types.CommandResult {
    _ = ctx;
    _ = args;
    if (surface == null) return mere.errors.MereError.Internal;
    return .{ .payload = .surface };
}

pub fn createCommand(allocator: std.mem.Allocator) !*command.Command {
    const cmd = try allocator.create(command.Command);
    cmd.* = command.Command.init(allocator, describe_meta, handleDescribe);
    return cmd;
}

/// Write the registered surface as a value in `jw`, which is how `--json`
/// carries it as a document's result.
pub fn writeSurface(allocator: std.mem.Allocator, jw: *std.json.Stringify) (DescribeError || error{NoSurface})!void {
    const s = surface orelse return error.NoSurface;
    try writeValue(allocator, jw, s.program_name, s.global_flags, s.root);
}

/// Write the registered surface as a document of its own, as `describe`
/// does without `--json`.
pub fn writeSurfaceDocument(allocator: std.mem.Allocator, out: *std.Io.Writer) (DescribeError || error{NoSurface})!void {
    const s = surface orelse return error.NoSurface;
    try writeDocument(allocator, out, s.program_name, s.global_flags, s.root);
}

/// Write the description as a document of its own, indented, with a final
/// newline.
pub fn writeDocument(
    allocator: std.mem.Allocator,
    out: *std.Io.Writer,
    program_name: []const u8,
    global_flags: []const types.Flag,
    root: ?*const command.Command,
) DescribeError!void {
    var jw: std.json.Stringify = .{ .writer = out, .options = .{ .whitespace = .indent_2 } };
    try writeValue(allocator, &jw, program_name, global_flags, root);
    try out.writeByte('\n');
}

fn writeValue(
    allocator: std.mem.Allocator,
    jw: *std.json.Stringify,
    program_name: []const u8,
    global_flags: []const types.Flag,
    root: ?*const command.Command,
) DescribeError!void {
    try jw.beginObject();
    try jw.objectField("schema_version");
    try jw.write(SCHEMA_VERSION);
    try jw.objectField("program");
    try jw.write(program_name);
    try jw.objectField("version");
    try jw.write(command.build_zon.version);

    try jw.objectField("global_flags");
    try writeFlags(jw, global_flags);

    try jw.objectField("commands");
    if (root) |r| {
        try writeSubcommands(allocator, jw, r);
    } else {
        try jw.beginArray();
        try jw.endArray();
    }

    try jw.objectField("results");
    try writeResults(jw);
    try jw.objectField("errors");
    try writeErrors(jw);
    try jw.endObject();
}

fn writeCommand(
    allocator: std.mem.Allocator,
    jw: *std.json.Stringify,
    cmd: *const command.Command,
) DescribeError!void {
    try jw.beginObject();
    try jw.objectField("name");
    try jw.write(cmd.meta.name);
    try jw.objectField("description");
    try jw.write(cmd.meta.description);
    if (cmd.meta.group) |g| {
        try jw.objectField("group");
        try jw.write(g);
    }
    if (cmd.meta.result) |result| {
        try jw.objectField("result");
        try jw.write(result);
    }

    try jw.objectField("args");
    try writeArgs(jw, cmd.meta.args);
    try jw.objectField("flags");
    try writeFlags(jw, cmd.meta.flags);
    try jw.objectField("examples");
    try jw.beginArray();
    for (cmd.meta.examples) |example| {
        try jw.beginObject();
        try jw.objectField("command");
        try jw.write(example.command);
        try jw.objectField("description");
        try jw.write(example.description);
        try jw.endObject();
    }
    try jw.endArray();

    if (cmd.subcommands.count() > 0) {
        try jw.objectField("commands");
        try writeSubcommands(allocator, jw, cmd);
    }
    try jw.endObject();
}

/// Emit a command's subcommands as a JSON array, sorted by name. Hidden
/// commands are omitted, matching what `--help` shows.
fn writeSubcommands(
    allocator: std.mem.Allocator,
    jw: *std.json.Stringify,
    parent: *const command.Command,
) DescribeError!void {
    var names: std.ArrayList([]const u8) = .empty;
    defer names.deinit(allocator);

    var it = parent.subcommands.iterator();
    while (it.next()) |entry| {
        if (entry.value_ptr.*.meta.hidden) continue;
        try names.append(allocator, entry.key_ptr.*);
    }

    std.mem.sort([]const u8, names.items, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lessThan);

    try jw.beginArray();
    for (names.items) |name| {
        try writeCommand(allocator, jw, parent.subcommands.get(name).?);
    }
    try jw.endArray();
}

fn writeArgs(jw: *std.json.Stringify, args: []const types.Arg) DescribeError!void {
    try jw.beginArray();
    for (args) |arg| {
        try jw.beginObject();
        try jw.objectField("name");
        try jw.write(arg.name);
        try jw.objectField("description");
        try jw.write(arg.description);
        try jw.objectField("required");
        try jw.write(arg.required);
        try jw.endObject();
    }
    try jw.endArray();
}

fn writeFlags(jw: *std.json.Stringify, flags: []const types.Flag) DescribeError!void {
    try jw.beginArray();
    for (flags) |flag| {
        try jw.beginObject();
        try jw.objectField("name");
        try jw.write(flag.name);
        if (flag.short) |s| {
            try jw.objectField("short");
            try jw.write(&[_]u8{s});
        }
        try jw.objectField("description");
        try jw.write(flag.description);
        try jw.objectField("type");
        try jw.write(flag.flag_type);
        if (flag.value_name) |v| {
            try jw.objectField("value_name");
            try jw.write(v);
        }
        if (flag.default_value) |d| {
            try jw.objectField("default");
            try jw.write(d);
        }
        try jw.objectField("value_optional");
        try jw.write(flag.value_optional);
        try jw.objectField("required");
        try jw.write(flag.required);
        try jw.endObject();
    }
    try jw.endArray();
}

/// The fields of each `--json` result, keyed by the name a command's
/// `result` gives, derived from the view types so they cannot drift from
/// what is written. `surface` is this document itself.
fn writeResults(jw: *std.json.Stringify) DescribeError!void {
    try jw.beginObject();
    inline for (@typeInfo(payload.Tag).@"enum".field_names) |name| {
        try jw.objectField(name);
        const View = payload.View(@field(payload.Tag, name));
        if (View == void) {
            try jw.write("object");
        } else {
            try writeType(jw, View);
        }
    }
    try jw.endObject();
}

/// A `--json` failure's fields, every code with its class, and every class
/// with its exit status.
fn writeErrors(jw: *std.json.Stringify) DescribeError!void {
    try jw.beginObject();
    try jw.objectField("fields");
    try writeType(jw, payload.ErrorView);
    try jw.objectField("codes");
    try jw.beginObject();
    inline for (@typeInfo(mere.errors.Code).@"enum".field_names) |name| {
        try jw.objectField(name);
        try jw.write(@field(mere.errors.Code, name).class());
    }
    try jw.endObject();
    try jw.objectField("classes");
    try jw.beginObject();
    inline for (@typeInfo(mere.errors.ExitClass).@"enum".field_names) |name| {
        try jw.objectField(name);
        try jw.write(@field(mere.errors.ExitClass, name).exitCode());
    }
    try jw.endObject();
    try jw.endObject();
}

/// Name a view type: "string", "integer" or "boolean"; `{"enum": [names]}`;
/// `{"nullable": type}`; `{"array": type}`; or `{"object": {field: type}}`
/// with fields in the order they are written. A view field of any other type
/// fails the build here, so every result `describe` lists can be named.
fn writeType(jw: *std.json.Stringify, comptime T: type) DescribeError!void {
    switch (@typeInfo(T)) {
        .bool => try jw.write("boolean"),
        .int => try jw.write("integer"),
        .@"enum" => |info| {
            try jw.beginObject();
            try jw.objectField("enum");
            try jw.beginArray();
            inline for (info.field_names) |name| try jw.write(name);
            try jw.endArray();
            try jw.endObject();
        },
        .optional => |info| {
            try jw.beginObject();
            try jw.objectField("nullable");
            try writeType(jw, info.child);
            try jw.endObject();
        },
        .pointer => |info| {
            if (info.size != .slice) @compileError("a --json view cannot hold the pointer type " ++ @typeName(T));
            if (info.child == u8) {
                try jw.write("string");
            } else {
                try jw.beginObject();
                try jw.objectField("array");
                try writeType(jw, info.child);
                try jw.endObject();
            }
        },
        .@"struct" => |info| {
            try jw.beginObject();
            try jw.objectField("object");
            try jw.beginObject();
            inline for (info.field_names, info.field_types) |name, field_type| {
                try jw.objectField(name);
                try writeType(jw, field_type);
            }
            try jw.endObject();
            try jw.endObject();
        },
        else => @compileError("`mere describe` cannot name the type " ++ @typeName(T) ++ " in a --json view"),
    }
}

// Tests

const testing = std.testing;

fn renderToBuffer(
    allocator: std.mem.Allocator,
    global_flags: []const types.Flag,
    root: ?*const command.Command,
) ![]u8 {
    var out_buf: std.Io.Writer.Allocating = .init(allocator);
    defer out_buf.deinit();
    try writeDocument(allocator, &out_buf.writer, "mere", global_flags, root);
    return try allocator.dupe(u8, out_buf.written());
}

fn noopHandler(_: *mere.Context, _: *const types.ParsedArgs) mere.errors.MereError!types.CommandResult {
    return types.CommandResult{ .success = true };
}

test "describe emits parseable JSON carrying the declared surface" {
    const allocator = testing.allocator;

    var root = command.Command.init(allocator, .{
        .name = "mere",
        .description = "Mere package management tool",
    }, noopHandler);
    defer root.deinit();

    var child = command.Command.init(allocator, .{
        .name = "install",
        .description = "Install packages",
        .group = "Package Management",
        .args = &[_]types.Arg{.{ .name = "package", .description = "Package to install" }},
        .flags = &[_]types.Flag{.{
            .name = "reinstall",
            .short = 'r',
            .description = "Reinstall even if present",
            .flag_type = .bool,
        }},
        .result = .change,
        .examples = &.{.{ .command = "mere install -r jq", .description = "Reinstall jq" }},
    }, noopHandler);
    defer child.deinit();
    try root.addSubcommand(&child);

    const globals = [_]types.Flag{.{
        .name = "root",
        .short = 'r',
        .description = "Install prefix",
        .flag_type = .string,
        .value_name = "PATH",
    }};

    const out = try renderToBuffer(allocator, globals[0..], &root);
    defer allocator.free(out);

    // Must actually be JSON, not merely look like it.
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, out, .{});
    defer parsed.deinit();

    const obj = parsed.value.object;
    try testing.expectEqual(@as(i64, SCHEMA_VERSION), obj.get("schema_version").?.integer);
    try testing.expectEqualStrings("mere", obj.get("program").?.string);
    try testing.expectEqualStrings(command.build_zon.version, obj.get("version").?.string);

    const gf = obj.get("global_flags").?.array;
    try testing.expectEqual(@as(usize, 1), gf.items.len);
    try testing.expectEqualStrings("root", gf.items[0].object.get("name").?.string);
    try testing.expectEqualStrings("r", gf.items[0].object.get("short").?.string);
    try testing.expectEqualStrings("string", gf.items[0].object.get("type").?.string);
    try testing.expectEqualStrings("PATH", gf.items[0].object.get("value_name").?.string);

    const cmds = obj.get("commands").?.array;
    try testing.expectEqual(@as(usize, 1), cmds.items.len);
    const install = cmds.items[0].object;
    try testing.expectEqualStrings("install", install.get("name").?.string);
    try testing.expectEqualStrings("Package Management", install.get("group").?.string);
    try testing.expectEqualStrings("change", install.get("result").?.string);
    try testing.expectEqualStrings("package", install.get("args").?.array.items[0].object.get("name").?.string);
    try testing.expectEqualStrings("bool", install.get("flags").?.array.items[0].object.get("type").?.string);
    const example = install.get("examples").?.array.items[0].object;
    try testing.expectEqualStrings("mere install -r jq", example.get("command").?.string);
    try testing.expectEqualStrings("Reinstall jq", example.get("description").?.string);
}

test "describe names every result's fields and every error code's class" {
    const allocator = testing.allocator;
    const out = try renderToBuffer(allocator, &.{}, null);
    defer allocator.free(out);
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, out, .{});
    defer parsed.deinit();
    const obj = parsed.value.object;

    const results = obj.get("results").?.object;
    try testing.expectEqual(@typeInfo(payload.Tag).@"enum".field_names.len, results.count());
    try testing.expectEqualStrings("object", results.get("surface").?.string);
    // search_hits: {"object": {"hits": {"array": {"object": {...}}}}}
    const hit = results.get("search_hits").?.object.get("object").?.object
        .get("hits").?.object.get("array").?.object.get("object").?.object;
    try testing.expectEqualStrings("string", hit.get("repository").?.string);
    try testing.expectEqualStrings("boolean", hit.get("local").?.string);
    try testing.expectEqualStrings("integer", hit.get("release").?.string);
    // Field order is the order they are written in.
    try testing.expectEqualStrings("repository", hit.keys()[0]);
    const profile = results.get("profiles").?.object.get("object").?.object
        .get("profiles").?.object.get("array").?.object.get("object").?.object;
    const state = profile.get("state").?.object.get("nullable").?.object.get("enum").?.array;
    try testing.expectEqualStrings("published", state.items[0].string);
    try testing.expectEqualStrings("empty", state.items[1].string);
    // etc_status: counts, then each drifted path with a nested enum.
    const etc_status = results.get("etc_status").?.object.get("object").?.object;
    for ([_][]const u8{ "differing", "missing", "unchanged", "drift" }, etc_status.keys()) |want, got| {
        try testing.expectEqualStrings(want, got);
    }
    try testing.expectEqualStrings("integer", etc_status.get("unchanged").?.string);
    const drift = etc_status.get("drift").?.object.get("array").?.object.get("object").?.object;
    try testing.expectEqualStrings("string", drift.get("path").?.string);
    try testing.expectEqualStrings("string", drift.get("package").?.string);
    const drift_state = drift.get("state").?.object.get("enum").?.array;
    try testing.expectEqual(@as(usize, 2), drift_state.items.len);
    try testing.expectEqualStrings("differing", drift_state.items[0].string);
    try testing.expectEqualStrings("missing", drift_state.items[1].string);
    // why: chains are arrays of arrays of names.
    const why = results.get("why").?.object.get("object").?.object;
    try testing.expectEqualStrings("string", why.get("chains").?.object.get("array").?.object.get("array").?.string);
    try testing.expectEqualStrings("boolean", why.get("matches_installed").?.string);
    // info: offered is a nullable object whose needs are objects.
    const info = results.get("info").?.object.get("object").?.object;
    const offered = info.get("offered").?.object.get("nullable").?.object.get("object").?.object;
    const need = offered.get("needs").?.object.get("array").?.object.get("object").?.object;
    try testing.expectEqualStrings("string", need.get("kind").?.string);
    const installed = info.get("installed").?.object.get("nullable").?.object.get("object").?.object;
    try testing.expectEqualStrings("integer", installed.get("size").?.object.get("nullable").?.string);
    // history: entries whose changes name a kind and nullable versions.
    const entry = results.get("history").?.object.get("object").?.object
        .get("entries").?.object.get("array").?.object.get("object").?.object;
    try testing.expectEqualStrings("integer", entry.get("created_at").?.object.get("nullable").?.string);
    const change = entry.get("changes").?.object.get("array").?.object.get("object").?.object;
    const kinds = change.get("kind").?.object.get("enum").?.array;
    try testing.expectEqual(@as(usize, 4), kinds.items.len);
    try testing.expectEqualStrings("rebuilt", kinds.items[3].string);
    const from = change.get("from").?.object.get("nullable").?.object.get("object").?.object;
    try testing.expectEqualStrings("integer", from.get("release").?.string);
    // service_status: detail is a nullable nested object.
    const service = results.get("service_status").?.object.get("object").?.object
        .get("services").?.object.get("array").?.object.get("object").?.object;
    try testing.expectEqualStrings("string", service.get("state").?.string);
    try testing.expectEqualStrings("essential", service.get("boot").?.object.get("enum").?.array.items[2].string);
    const detail = service.get("detail").?.object.get("nullable").?.object.get("object").?.object;
    try testing.expectEqualStrings("string", detail.get("logs").?.object.get("nullable").?.string);

    const errors = obj.get("errors").?.object;
    const codes = errors.get("codes").?.object;
    try testing.expectEqual(@typeInfo(mere.errors.Code).@"enum".field_names.len, codes.count());
    try testing.expectEqualStrings("refused", codes.get("unsatisfiable").?.string);
    try testing.expectEqualStrings("usage", codes.get("json_unsupported").?.string);
    try testing.expectEqual(@as(i64, 5), errors.get("classes").?.object.get("transient").?.integer);
    const fields = errors.get("fields").?.object.get("object").?.object;
    try testing.expectEqualStrings("string", fields.get("hint").?.object.get("nullable").?.string);
}

// Subcommands live in a StringHashMap, whose iteration order is not defined. A
// consumer diffing describe output across runs must not see phantom changes.
test "describe output is byte-identical across runs" {
    const allocator = testing.allocator;

    var root = command.Command.init(allocator, .{ .name = "mere", .description = "root" }, noopHandler);
    defer root.deinit();

    var subs: [6]command.Command = undefined;
    const names = [_][]const u8{ "verify", "install", "gc", "shell", "build", "search" };
    for (names, 0..) |n, i| {
        subs[i] = command.Command.init(allocator, .{ .name = n, .description = "d" }, noopHandler);
        try root.addSubcommand(&subs[i]);
    }
    defer for (&subs) |*s| s.deinit();

    const first = try renderToBuffer(allocator, &.{}, &root);
    defer allocator.free(first);
    const second = try renderToBuffer(allocator, &.{}, &root);
    defer allocator.free(second);
    try testing.expectEqualStrings(first, second);

    // ...and sorted, so the order is predictable rather than merely stable.
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, first, .{});
    defer parsed.deinit();
    const cmds = parsed.value.object.get("commands").?.array;
    var prev: []const u8 = "";
    for (cmds.items) |c| {
        const name = c.object.get("name").?.string;
        try testing.expect(std.mem.lessThan(u8, prev, name));
        prev = name;
    }
}

test "describe omits hidden commands" {
    const allocator = testing.allocator;

    var root = command.Command.init(allocator, .{ .name = "mere", .description = "root" }, noopHandler);
    defer root.deinit();
    var shown = command.Command.init(allocator, .{ .name = "shown", .description = "d" }, noopHandler);
    defer shown.deinit();
    // A name no result documents, so finding it can only mean the command.
    var hidden = command.Command.init(allocator, .{ .name = "hidden-probe", .description = "d", .hidden = true }, noopHandler);
    defer hidden.deinit();
    try root.addSubcommand(&shown);
    try root.addSubcommand(&hidden);

    const out = try renderToBuffer(allocator, &.{}, &root);
    defer allocator.free(out);

    try testing.expect(std.mem.indexOf(u8, out, "\"shown\"") != null);
    try testing.expect(std.mem.indexOf(u8, out, "hidden-probe") == null);
}

test "describe nests subcommands and still parses" {
    const allocator = testing.allocator;

    var root = command.Command.init(allocator, .{ .name = "mere", .description = "root" }, noopHandler);
    defer root.deinit();
    var dev = command.Command.init(allocator, .{ .name = "dev", .description = "Developer tooling" }, noopHandler);
    defer dev.deinit();
    var import_cmd = command.Command.init(allocator, .{ .name = "import", .description = "Import packages" }, noopHandler);
    defer import_cmd.deinit();
    try dev.addSubcommand(&import_cmd);
    try root.addSubcommand(&dev);

    const out = try renderToBuffer(allocator, &.{}, &root);
    defer allocator.free(out);

    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, out, .{});
    defer parsed.deinit();
    const dev_obj = parsed.value.object.get("commands").?.array.items[0].object;
    try testing.expectEqualStrings("dev", dev_obj.get("name").?.string);
    const nested = dev_obj.get("commands").?.array;
    try testing.expectEqualStrings("import", nested.items[0].object.get("name").?.string);
}

// A description containing a quote or newline must not produce a document that
// every consumer then fails to parse.
test "describe escapes characters that would break the document" {
    const allocator = testing.allocator;

    var root = command.Command.init(allocator, .{ .name = "mere", .description = "root" }, noopHandler);
    defer root.deinit();
    var odd = command.Command.init(allocator, .{
        .name = "odd",
        .description = "has \"quotes\", a \\ backslash, and a\nnewline",
    }, noopHandler);
    defer odd.deinit();
    try root.addSubcommand(&odd);

    const out = try renderToBuffer(allocator, &.{}, &root);
    defer allocator.free(out);

    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, out, .{});
    defer parsed.deinit();
    const desc = parsed.value.object.get("commands").?.array.items[0].object.get("description").?.string;
    try testing.expectEqualStrings("has \"quotes\", a \\ backslash, and a\nnewline", desc);
}

test "describe handles a root with no subcommands" {
    const allocator = testing.allocator;
    var root = command.Command.init(allocator, .{ .name = "mere", .description = "root" }, noopHandler);
    defer root.deinit();

    const out = try renderToBuffer(allocator, &.{}, &root);
    defer allocator.free(out);

    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, out, .{});
    defer parsed.deinit();
    try testing.expectEqual(@as(usize, 0), parsed.value.object.get("commands").?.array.items.len);
}
