//! Bare `mere`: where you are and what to run next, in place of the list
//! of every command. Text for people; a script asks `mere profile list
//! --json` or `mere doctor --json`.

const std = @import("std");
const mere = @import("mere");
const orientation = mere.orientation;

pub const Suggestion = struct {
    /// Without the program name or --root.
    command: []const u8,
    description: []const u8,
};

/// The commands shown on an initialized root. Tests check each against the
/// command tree.
pub const suggestions = [_]Suggestion{
    .{ .command = "search <name>", .description = "find a package" },
    .{ .command = "install -p dev <package>", .description = "install into a profile of your own" },
    .{ .command = "upgrade -n", .description = "preview upgrades" },
    .{ .command = "history", .description = "what changed, and when" },
    .{ .command = "doctor", .description = "check this root" },
};

/// The commands shown on a root that is not initialized.
pub const init_suggestions = [_]Suggestion{
    .{ .command = "store init -n", .description = "show what starting it would create" },
    .{ .command = "store init", .description = "start it, with the official repository" },
};

/// At most this many named profiles are listed; the rest are counted.
const max_profiles = 6;

pub fn write(allocator: std.mem.Allocator, out: *std.Io.Writer, o: *const orientation.Orientation, root: []const u8, version: []const u8) !void {
    var root_buf: [std.fs.max_path_bytes + 16]u8 = undefined;
    const root_flag = mere.errors.rootFlag(&root_buf, root);
    var age_arena: std.heap.ArenaAllocator = .init(allocator);
    defer age_arena.deinit();

    try out.print("mere {s}, root {s}\n\n", .{ version, root });
    switch (o.root) {
        .not_initialized => {
            try out.print("{s} is not initialized.\n\n", .{root});
            try writeSuggestions(out, root_flag, &init_suggestions);
        },
        .unreadable => |why| {
            try out.print("{s}/mere/store cannot be read: {s}\n\n", .{ std.mem.trimEnd(u8, root, "/"), why });
            try writeSuggestions(out, root_flag, suggestions[suggestions.len - 1 ..]);
        },
        .initialized => |init| {
            try out.writeAll("System profile   ");
            switch (init.system) {
                .unreadable => |why| try out.print("cannot be read: {s}\n", .{why}),
                .read => |s| if (s.current) |n| {
                    try out.print("generation {d} ({d} on disk)", .{ n, s.generations });
                    if (s.packages) |count| try out.print(", {d} package{s}", .{ count, if (count == 1) "" else "s" });
                    try out.writeAll("\n");
                } else try out.writeAll("nothing installed\n"),
            }

            try out.writeAll("Profiles         ");
            switch (init.profiles) {
                .unreadable => |why| try out.print("cannot be read: {s}\n", .{why}),
                .read => |list| {
                    if (list.len == 0) try out.writeAll("none");
                    for (list[0..@min(list.len, max_profiles)], 0..) |profile, i| {
                        if (i > 0) try out.writeAll(", ");
                        try out.writeAll(profile.name);
                        switch (profile.state) {
                            .published => |gen| if (gen) |n| try out.print(" (generation {d})", .{n}),
                            .empty => try out.writeAll(" (empty)"),
                            .broken => try out.writeAll(" (broken)"),
                            .unreadable => try out.writeAll(" (unreadable)"),
                        }
                    }
                    if (list.len > max_profiles) try out.print(", and {d} more", .{list.len - max_profiles});
                    try out.writeAll("\n");
                },
            }

            try out.writeAll("Repositories     ");
            switch (init.repositories) {
                .unreadable => |why| try out.print("cannot be read: {s}\n", .{why}),
                .read => |list| {
                    if (list.len == 0) try out.writeAll("none configured");
                    for (list, 0..) |repo, i| {
                        if (i > 0) try out.writeAll(", ");
                        try out.writeAll(repo.name);
                        switch (repo.sync) {
                            .local => try out.writeAll(" (local)"),
                            .synced => |at| try out.print(" (synced {s})", .{try mere.doctor.age(age_arena.allocator(), o.now, at)}),
                            .never_synced => try out.writeAll(" (never synced)"),
                            .unknown => try out.writeAll(" (sync record unreadable)"),
                        }
                    }
                    try out.writeAll("\n");
                },
            }

            try out.writeAll("\nCommon commands:\n");
            try writeSuggestions(out, root_flag, &suggestions);
        },
    }
    try out.writeAll("\n'mere --help' lists every command; 'mere help <topic>' has guides.\n");
}

fn writeSuggestions(out: *std.Io.Writer, root_flag: []const u8, list: []const Suggestion) !void {
    var widest: usize = 0;
    for (list) |s| widest = @max(widest, root_flag.len + s.command.len);
    for (list) |s| {
        try out.print("  mere {s}{s}", .{ root_flag, s.command });
        try out.splatByteAll(' ', widest - root_flag.len - s.command.len + 3);
        try out.print("{s}\n", .{s.description});
    }
}

const testing = std.testing;

fn render(o: *const orientation.Orientation, root: []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    errdefer out.deinit();
    try write(testing.allocator, &out.writer, o, root, "1.2.3");
    return out.toOwnedSlice();
}

fn fixture(root: orientation.Root) orientation.Orientation {
    return .{ .arena = .init(testing.allocator), .now = 7200, .root = root };
}

test "an initialized root shows its profiles, repositories and common commands" {
    const profiles = [_]orientation.Profile{
        .{ .name = "dev", .state = .{ .published = 3 } },
        .{ .name = "old", .state = .{ .published = null } },
        .{ .name = "tools", .state = .empty },
    };
    const repos = [_]orientation.Repository{
        .{ .name = "core", .sync = .{ .synced = 0 } },
        .{ .name = "mine", .sync = .local },
    };
    var o = fixture(.{ .initialized = .{
        .system = .{ .read = .{ .current = 42, .generations = 5, .packages = 312 } },
        .profiles = .{ .read = &profiles },
        .repositories = .{ .read = &repos },
    } });
    defer o.arena.deinit();
    const text = try render(&o, "/");
    defer testing.allocator.free(text);
    try testing.expectEqualStrings(
        \\mere 1.2.3, root /
        \\
        \\System profile   generation 42 (5 on disk), 312 packages
        \\Profiles         dev (generation 3), old, tools (empty)
        \\Repositories     core (synced 2 hours ago), mine (local)
        \\
        \\Common commands:
        \\  mere search <name>              find a package
        \\  mere install -p dev <package>   install into a profile of your own
        \\  mere upgrade -n                 preview upgrades
        \\  mere history                    what changed, and when
        \\  mere doctor                     check this root
        \\
        \\'mere --help' lists every command; 'mere help <topic>' has guides.
        \\
    , text);
}

test "an uninitialized root shows how to start it, with --root" {
    var o = fixture(.not_initialized);
    defer o.arena.deinit();
    const text = try render(&o, "/srv/test");
    defer testing.allocator.free(text);
    try testing.expectEqualStrings(
        \\mere 1.2.3, root /srv/test
        \\
        \\/srv/test is not initialized.
        \\
        \\  mere --root /srv/test store init -n   show what starting it would create
        \\  mere --root /srv/test store init      start it, with the official repository
        \\
        \\'mere --help' lists every command; 'mere help <topic>' has guides.
        \\
    , text);
}

test "a part that cannot be read says why, and many profiles are counted" {
    var names: [max_profiles + 2]orientation.Profile = undefined;
    for (&names, 0..) |*p, i| p.* = .{ .name = "p", .state = if (i == 0) .broken else .unreadable };
    var o = fixture(.{ .initialized = .{
        .system = .{ .unreadable = "permission denied" },
        .profiles = .{ .read = &names },
        .repositories = .{ .read = &.{} },
    } });
    defer o.arena.deinit();
    const text = try render(&o, "/");
    defer testing.allocator.free(text);
    try testing.expect(std.mem.indexOf(u8, text, "System profile   cannot be read: permission denied\n") != null);
    try testing.expect(std.mem.indexOf(u8, text, "Profiles         p (broken), p (unreadable), ") != null);
    try testing.expect(std.mem.indexOf(u8, text, ", and 2 more\n") != null);
    try testing.expect(std.mem.indexOf(u8, text, "Repositories     none configured\n") != null);
}
