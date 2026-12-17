//! `mere history`: a profile's generations, when each was made and what it
//! changed.

const std = @import("std");
const mere = @import("mere");
const types = @import("../types.zig");
const command = @import("../command.zig");
const generation_cmd = @import("generation.zig");
const MereError = types.MereError;
const History = mere.history.History;
const profile_layout = mere.profile_layout;

pub const meta = command.CommandMeta{
    .group = "Package Management",
    .order = 55,
    .name = "history",
    .description = "Show a profile's generations: when each was made and which packages it changed",
    .result = .history,
    .flags = &[_]types.Flag{.{
        .name = "profile",
        .short = 'p',
        .description = "Profile whose history to show (default: system)",
        .flag_type = .string,
    }},
    .examples = &[_]types.Example{
        .{ .command = "mere history", .description = "List the system profile's generations and what each changed" },
        .{ .command = "mere history -p dev", .description = "The same for the profile named dev" },
    },
};

pub fn handleHistory(ctx: *mere.Context, args: *const types.ParsedArgs) MereError!types.CommandResult {
    const name = args.getString("profile") orelse "system";
    const system = std.mem.eql(u8, name, "system");
    const profile_dir = if (system)
        std.fs.path.join(ctx.allocator, &.{ ctx.root_path, "mere", "profiles", "system" }) catch return MereError.OutOfMemory
    else switch (try generation_cmd.namedProfileDir(ctx, name)) {
        .dir => |dir| dir,
        .refused => |result| return result,
    };
    defer ctx.allocator.free(profile_dir);
    const store_root = std.fs.path.join(ctx.allocator, &.{ ctx.root_path, "mere", "store" }) catch return MereError.OutOfMemory;
    defer ctx.allocator.free(store_root);

    const history = read(ctx, store_root, profile_dir, system) catch |err|
        return try command.errorResult(ctx, err, null);
    errdefer history.destroy(ctx.allocator);
    history.profile = try history.arena.allocator().dupe(u8, name);
    return .{ .success = true, .payload = .{ .history = history } };
}

/// Read the profile's history. A reading taken without the store lock that
/// is not settled may be a change seen midway, so it is read again under
/// the lock when the lock can be taken (§15.3.1). A system profile that
/// does not exist yet has an empty history.
fn read(ctx: *mere.Context, store_root: []const u8, profile_dir: []const u8, system: bool) !*History {
    const io = mere.path.currentIo();
    // The system profile is opened as its own commands open it; a named
    // one without following a link (§15.3.1).
    const opened = if (system)
        std.Io.Dir.openDirAbsolute(io, profile_dir, .{ .iterate = true })
    else
        profile_layout.openProfile(profile_dir);
    var dir = opened catch |err| return switch (err) {
        error.FileNotFound => if (system) History.create(ctx.allocator) else ctx.fail(error.ProfileNotFound, profile_dir, null),
        error.AccessDenied, error.PermissionDenied => ctx.fail(error.PermissionDenied, profile_dir, "failed to open profile directory"),
        else => ctx.failFmt(error.FileSystem, profile_dir, "failed to open profile directory: {s}", .{@errorName(err)}),
    };
    defer dir.close(io);
    const kind: mere.history.ProfileKind = if (system) .system else .named;
    const first = try readIn(ctx, store_root, dir, profile_dir, kind);
    if (settled(first) or ctx.store_lock_depth > 0) return first;
    ctx.acquireStoreLock() catch return first;
    defer ctx.releaseStoreLock();
    first.destroy(ctx.allocator);
    return readIn(ctx, store_root, dir, profile_dir, kind);
}

/// Whether a reading looks like no change was under way: the profile is
/// not broken, a generation is active when there are any (as `generation
/// list -p` decides), and the newest manifest, the only one a change may
/// still be writing, could be read. A lasting problem with an older
/// manifest does not make every reading wait for the lock.
fn settled(history: *const History) bool {
    if (history.problem != null) return false;
    if (history.entries.len == 0) return true;
    if (history.entries[history.entries.len - 1].problem != null) return false;
    for (history.entries) |entry| if (entry.current) return true;
    return false;
}

fn readIn(ctx: *mere.Context, store_root: []const u8, dir: std.Io.Dir, profile_dir: []const u8, kind: mere.history.ProfileKind) !*History {
    return mere.history.readIn(ctx.allocator, store_root, dir, kind) catch |err|
        ctx.fail(err, profile_dir, "failed to read the profile's history");
}

pub fn createCommand(allocator: std.mem.Allocator) !*command.Command {
    const cmd = try allocator.create(command.Command);
    cmd.* = command.Command.init(allocator, meta, handleHistory);
    return cmd;
}
