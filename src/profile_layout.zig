// Finding a named profile's active realization (spec §15.3.1).
//
// A named profile is read in one of two layouts: generational (`gen-N/`
// directories and a `current` symlink) or the older single-root layout
// (one `root/` directory). Every reader finds the realization to use by
// the same ordered rules, so a profile reads the same way to every command
// and to GC, whatever layout it is in and wherever a conversion or a first
// publish was interrupted.
//
// The profile's own entries (`current`, `root`, `gen-N`, `profile.kdl`)
// are examined without following symbolic links and relative to the open
// profile directory, never by path: a profile directory can be written by
// its user while Mere acts in it as another user, such as root running
// `mere store clean`, and a link where a directory or file is expected is
// never trusted. What is created there is given the directory's owner.
//
// Before a change, and in `mere store clean`, `prepareIn` brings a profile
// to the generational layout: it finishes or performs adoption, converts,
// publishes `current` and creates the compatibility link, so a change then
// only adds a generation and moves `current`, and clean can apply the
// retention policy (`retention`, `removeLeftovers`).

const std = @import("std");
const generation = @import("generation.zig");
const path = @import("path.zig");
const publish = @import("publish.zig");
const store = @import("store.zig");
const Context = @import("mere.zig").Context;
const errors = @import("errors.zig");

pub const ROOT_NAME = "root";
/// Records an adoption in progress: a link to the generation a `root/`
/// directory beside `current` is being renamed to (§15.3.1).
pub const ADOPTING_NAME = ".adopting";
/// The compatibility link's target: `root -> current`.
const COMPAT_TARGET = generation.CURRENT_SYMLINK;

const Std = errors.StandardErrors;
pub const Error = Std.OutOfMemory || Std.FileSystem || Std.PermissionDenied;

/// Which rule of §15.3.1 selected a realization.
pub const Rule = enum {
    /// 1: `current` names a generation.
    current,
    /// 2: a real `root/` directory, the single-root layout.
    single_root,
    /// 3: the highest-numbered generation lacks the `generation`
    /// property: a `root/` renamed by an interrupted conversion.
    interrupted_conversion,
    /// 4: the only generation: a first publish interrupted before
    /// `current`, or a `current` lost while naming it.
    only_generation,
};

pub const Broken = enum {
    /// `current` exists but is not a symlink to a `gen-<digits>` directory.
    invalid_current,
    /// Generations exist but no rule selects one: `current` was lost.
    lost_current,

    pub fn describe(self: Broken) []const u8 {
        return switch (self) {
            .invalid_current => "its 'current' is not a link to a generation directory",
            .lost_current => "it has generations but no 'current'",
        };
    }
};

pub const Active = union(enum) {
    /// Nothing installed: no `current`, no `root/`, no generations.
    none,
    realization: Realization,
    broken: Broken,
};

pub const Realization = struct {
    rule: Rule,
    /// The generation number; null for a single-root realization.
    generation: ?u32,

    /// The realization directory's path. Caller frees.
    pub fn dirPath(self: Realization, allocator: std.mem.Allocator, profile_dir: []const u8) Error![]u8 {
        if (self.generation) |n| {
            return allocator.print("{s}/" ++ generation.GENERATION_PREFIX ++ "{d}", .{ profile_dir, n }) catch error.OutOfMemory;
        }
        return std.fs.path.join(allocator, &.{ profile_dir, ROOT_NAME }) catch error.OutOfMemory;
    }
};

/// Find the active realization of the named profile at `profile_dir`.
///
/// A broken result read without the store lock may be a conversion or a
/// change observed midway, so it is read again under the lock when the
/// lock can be taken (§15.3.1).
pub fn resolve(ctx: *Context, store_root: []const u8, profile_dir: []const u8) Error!Active {
    const first = try resolveUnlocked(ctx, store_root, profile_dir);
    if (first != .broken or ctx.store_lock_depth > 0) return first;
    ctx.acquireStoreLock() catch return first;
    defer ctx.releaseStoreLock();
    return resolveUnlocked(ctx, store_root, profile_dir);
}

/// The active realization of a named profile, or null when nothing is
/// installed. A broken profile fails with InvalidInput and a record that
/// names the profile and why it cannot be read.
pub fn activeRealization(ctx: *Context, store_root: []const u8, profile_dir: []const u8) (Error || error{InvalidInput})!?Realization {
    switch (try resolve(ctx, store_root, profile_dir)) {
        .none => return null,
        .realization => |r| return r,
        .broken => |why| return ctx.failFmt(error.InvalidInput, profile_dir, "profile is broken: {s}", .{why.describe()}),
    }
}

/// The active realization's directory, or null when nothing is installed;
/// as activeRealization. Caller frees.
pub fn activeDir(ctx: *Context, store_root: []const u8, profile_dir: []const u8) (Error || error{InvalidInput})!?[]u8 {
    const realization = try activeRealization(ctx, store_root, profile_dir) orelse return null;
    return try realization.dirPath(ctx.allocator, profile_dir);
}

/// A named profile as `mere profile list` reports it.
pub const Summary = struct {
    /// A broken profile is reported, not failed.
    active: Active,
    /// How many generation directories it has.
    generations: usize,
    /// It holds a change from an older release that takes effect only when
    /// a change or `mere store clean` adopts it (§15.3.1).
    awaiting_adoption: bool,
};

/// Summarize the named profile at `profile_dir`. A broken result is read
/// again under the store lock when the lock can be taken, as in resolve.
pub fn summarize(ctx: *Context, store_root: []const u8, profile_dir: []const u8) Error!Summary {
    const first = try summarizeUnlocked(ctx, store_root, profile_dir);
    if (first.active != .broken or ctx.store_lock_depth > 0) return first;
    ctx.acquireStoreLock() catch return first;
    defer ctx.releaseStoreLock();
    return summarizeUnlocked(ctx, store_root, profile_dir);
}

/// `summarize` without the store lock, for a reader that must not wait:
/// a profile caught in the middle of a change may read as broken.
pub fn summarizeUnlocked(ctx: *Context, store_root: []const u8, profile_dir: []const u8) Error!Summary {
    const io = path.currentIo();
    var dir = openProfile(profile_dir) catch |err| return switch (err) {
        error.FileNotFound => .{ .active = .none, .generations = 0, .awaiting_adoption = false },
        else => openFailure(ctx, err, profile_dir),
    };
    defer dir.close(io);
    const active = try resolveIn(ctx, store_root, dir, profile_dir);
    const all = try listGenerationsIn(ctx, dir, profile_dir);
    defer ctx.allocator.free(all);
    return .{ .active = active, .generations = all.len, .awaiting_adoption = try awaitingAdoptionIn(ctx, dir, profile_dir) };
}

/// Whether the named profile at `profile_dir` holds a change from an older
/// release awaiting adoption; false when it does not exist.
pub fn awaitingAdoption(ctx: *Context, profile_dir: []const u8) Error!bool {
    const io = path.currentIo();
    var dir = openProfile(profile_dir) catch |err| return switch (err) {
        error.FileNotFound => false,
        else => openFailure(ctx, err, profile_dir),
    };
    defer dir.close(io);
    return awaitingAdoptionIn(ctx, dir, profile_dir);
}

/// Whether the profile open as `dir` holds a change from an older release
/// that readers do not see yet: a real `root/` beside `current`, or an
/// adoption an interruption left recorded in `.adopting` whose generation
/// `current` does not name yet. Adoption happens only beside `current`:
/// without one, readers select `root/` or a generation by the other rules,
/// so nothing is held back from them.
pub fn awaitingAdoptionIn(ctx: *Context, dir: std.Io.Dir, profile_dir: []const u8) Error!bool {
    if (try entryKind(ctx, dir, profile_dir, generation.CURRENT_SYMLINK) == null) return false;
    if (try entryKind(ctx, dir, profile_dir, ROOT_NAME) == .directory) return true;
    if (try entryKind(ctx, dir, profile_dir, ADOPTING_NAME) != .sym_link) return false;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const len = dir.readLink(path.currentIo(), ADOPTING_NAME, &buf) catch |err| return fsFailure(ctx, err, profile_dir, "read the adoption record", .{});
    const number = generation.parseGenerationNumber(buf[0..len]) orelse return false;
    return try entryKind(ctx, dir, profile_dir, buf[0..len]) == .directory and !currentNames(dir, number);
}

/// Open a named profile directory for reading and changing it: a link
/// there is not followed, so it fails as NotDir or SymLinkLoop.
pub fn openProfile(profile_dir: []const u8) std.Io.Dir.OpenError!std.Io.Dir {
    return std.Io.Dir.openDirAbsolute(path.currentIo(), profile_dir, .{ .iterate = true, .follow_symlinks = false });
}

/// The Error for a profile directory that could not be opened, recording why.
pub fn openFailure(ctx: *Context, err: std.Io.Dir.OpenError, profile_dir: []const u8) Error {
    return fsFailure(ctx, err, profile_dir, "open the profile", .{});
}

/// The rules of §15.3.1, applied once with no lock taken.
pub fn resolveUnlocked(ctx: *Context, store_root: []const u8, profile_dir: []const u8) Error!Active {
    const io = path.currentIo();
    var dir = openProfile(profile_dir) catch |err| return switch (err) {
        error.FileNotFound => .none,
        else => openFailure(ctx, err, profile_dir),
    };
    defer dir.close(io);
    return resolveIn(ctx, store_root, dir, profile_dir);
}

/// The rules of §15.3.1 for the profile open as `dir`, as openProfile opens
/// it; `profile_dir` only names it in records.
pub fn resolveIn(ctx: *Context, store_root: []const u8, dir: std.Io.Dir, profile_dir: []const u8) Error!Active {
    const io = path.currentIo();

    // Rule 1: `current`.
    if (try entryKind(ctx, dir, profile_dir, generation.CURRENT_SYMLINK)) |kind| {
        if (kind != .sym_link) return .{ .broken = .invalid_current };
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const len = dir.readLink(io, generation.CURRENT_SYMLINK, &buf) catch |err| return fsFailure(ctx, err, profile_dir, "read current", .{});
        const number = generation.parseGenerationNumber(buf[0..len]) orelse return .{ .broken = .invalid_current };
        if (try entryKind(ctx, dir, profile_dir, buf[0..len]) != .directory) return .{ .broken = .invalid_current };
        return .{ .realization = .{ .rule = .current, .generation = number } };
    }

    // Rule 2: a real `root/` directory. A `root` symlink is the
    // compatibility link for older releases, never a realization.
    if (try entryKind(ctx, dir, profile_dir, ROOT_NAME) == .directory) {
        return .{ .realization = .{ .rule = .single_root, .generation = null } };
    }

    // Rules 3 to 5 look at the generations.
    var count: usize = 0;
    var highest: u32 = 0;
    var iter = dir.iterate();
    while (iter.next(io) catch |err| return fsFailure(ctx, err, profile_dir, "list the profile", .{})) |entry| {
        if (entry.kind != .directory) continue;
        const number = generation.parseGenerationNumber(entry.name) orelse continue;
        count += 1;
        highest = @max(highest, number);
    }
    if (count == 0) return .none;

    // Rule 3: the highest-numbered generation has no `generation` property.
    const prior_record = ctx.diagnostic_context;
    if (readGenerationManifest(ctx, store_root, dir, profile_dir, highest)) |manifest| {
        var owned = manifest;
        defer owned.deinit();
        if (owned.generation == null) {
            return .{ .realization = .{ .rule = .interrupted_conversion, .generation = highest } };
        }
    } else |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.PermissionDenied => return error.PermissionDenied,
        // An unreadable manifest selects nothing by rule 3; rule 4 does
        // not depend on it, and readers report the manifest themselves.
        else => ctx.diagnostic_context = prior_record,
    }

    // Rule 4: the only generation.
    if (count == 1) return .{ .realization = .{ .rule = .only_generation, .generation = highest } };

    // Rule 5: generations that no rule selects.
    return .{ .broken = .lost_current };
}

pub const Prepared = struct {
    /// The generation `current` names afterwards; null when nothing is
    /// installed.
    current: ?u32,
    /// Whether an older release's change was adopted, so the active
    /// realization is not the one the caller read before preparing.
    adopted: bool,
};

pub const PrepareError = Error || error{InvalidInput};

/// Bring a named profile to the generational layout before a change
/// (§15.3.1). In order: finish an interrupted adoption; adopt a `root/`
/// directory found beside `current`; convert a profile found by rule 2, 3
/// or 4, renaming `root/` to the next generation and publishing `current`;
/// and create the compatibility link `root -> current`. Each step is
/// durable before the next, so an interruption leaves a state the rules
/// read correctly and the next preparation completes. A broken profile is
/// refused, and so is one whose directory another user owns: a change
/// builds its generation by path, so it runs only as the directory's owner
/// (§15.3.1). A missing profile directory is created first, so the change
/// never builds in one another user made in the meantime. The caller holds
/// the store lock.
pub fn prepareForChange(ctx: *Context, store_root: []const u8, profile_dir: []const u8) PrepareError!Prepared {
    return prepareForChangeAs(ctx, store_root, profile_dir, std.os.linux.geteuid());
}

/// prepareForChange for a change made as `euid`.
fn prepareForChangeAs(ctx: *Context, store_root: []const u8, profile_dir: []const u8, euid: std.os.linux.uid_t) PrepareError!Prepared {
    const io = path.currentIo();
    path.ensureDirExists(profile_dir) catch |err|
        return fsFailure(ctx, err, profile_dir, "create the profile directory", .{});
    var dir = openProfile(profile_dir) catch |err|
        return openFailure(ctx, err, profile_dir);
    defer dir.close(io);
    try checkOwner(ctx, dir, profile_dir, euid);
    return prepareIn(ctx, store_root, dir, profile_dir);
}

/// Refuse a change to the profile open as `dir` unless `euid` owns the
/// directory (§15.3.1).
fn checkOwner(ctx: *Context, dir: std.Io.Dir, profile_dir: []const u8, euid: std.os.linux.uid_t) PrepareError!void {
    const owner = try ownerOf(ctx, dir, profile_dir);
    try requireOwner(ctx, profile_dir, owner.uid, euid);
}

/// Refuse a change to a profile whose directory `owner_uid` owns, made
/// as `euid`, unless they are the same user (§15.3.1).
fn requireOwner(ctx: *Context, profile_dir: []const u8, owner_uid: std.os.linux.uid_t, euid: std.os.linux.uid_t) PrepareError!void {
    if (owner_uid == euid) return;
    return ctx.failWith(error.PermissionDenied, .{
        .subject = profile_dir,
        .hint = "run the command as the user who owns the profile directory",
    }, "the profile directory belongs to uid {d}; only its owner may change the profile", .{owner_uid});
}

pub const ManageError = PrepareError || error{ ProfileNotFound, GenerationNotFound, CannotDeleteActive };

/// A named profile open to manage its generations (§15.10).
pub const Managed = struct {
    dir: std.Io.Dir,
    /// The generation `current` names; null when nothing is installed.
    current: ?u32,

    pub fn close(self: *Managed) void {
        self.dir.close(path.currentIo());
    }
};

/// Open an existing named profile to keep, unkeep or delete its
/// generations. Managing generations is a change, so it runs only as the
/// directory's owner, and the profile is first prepared as for any change
/// (prepareIn): after that `current` names the active realization, however
/// it was found. The caller holds the store lock.
pub fn openForManagement(ctx: *Context, store_root: []const u8, profile_dir: []const u8) ManageError!Managed {
    return openForManagementAs(ctx, store_root, profile_dir, std.os.linux.geteuid());
}

fn openForManagementAs(ctx: *Context, store_root: []const u8, profile_dir: []const u8, euid: std.os.linux.uid_t) ManageError!Managed {
    const io = path.currentIo();
    var dir = openProfile(profile_dir) catch |err| return switch (err) {
        error.FileNotFound => ctx.fail(error.ProfileNotFound, profile_dir, null),
        else => openFailure(ctx, err, profile_dir),
    };
    errdefer dir.close(io);
    try checkOwner(ctx, dir, profile_dir, euid);
    const prepared = try prepareIn(ctx, store_root, dir, profile_dir);
    return .{ .dir = dir, .current = prepared.current };
}

/// Mark `gen-<number>` as explicitly kept, with an optional note (§12).
pub fn keepGeneration(ctx: *Context, managed: Managed, profile_dir: []const u8, number: u32, note: ?[]const u8) ManageError!void {
    const io = path.currentIo();
    var gen_dir = try openManagedGeneration(ctx, managed, profile_dir, number);
    defer gen_dir.close(io);
    try writeMarker(ctx, gen_dir, profile_dir, KEEP_MARKER, "");
    if (note) |text| try writeMarker(ctx, gen_dir, profile_dir, KEEP_NOTE, text);
}

/// Remove `gen-<number>`'s keep marker and note, if any. The generation may
/// still be kept by the retention window.
pub fn unkeepGeneration(ctx: *Context, managed: Managed, profile_dir: []const u8, number: u32) ManageError!void {
    const io = path.currentIo();
    var gen_dir = try openManagedGeneration(ctx, managed, profile_dir, number);
    defer gen_dir.close(io);
    for ([_][]const u8{ KEEP_MARKER, KEEP_NOTE }) |name| {
        gen_dir.deleteFile(io, name) catch |err| switch (err) {
            error.FileNotFound => {},
            else => return fsFailure(ctx, err, profile_dir, "remove gen-{d}/{s}", .{ number, name }),
        };
    }
}

/// Delete `gen-<number>`, unless it is the active realization.
pub fn deleteGeneration(ctx: *Context, managed: Managed, profile_dir: []const u8, number: u32) ManageError!void {
    if (managed.current == number) {
        return ctx.failFmt(error.CannotDeleteActive, profile_dir, "gen-{d} is the profile's current generation", .{number});
    }
    var gen_dir = try openManagedGeneration(ctx, managed, profile_dir, number);
    gen_dir.close(path.currentIo());
    try removeGeneration(ctx, managed.dir, profile_dir, number);
}

pub const ActivateError = ManageError || error{CorruptData};

/// How `activateGeneration` checks the target generation's store objects.
pub const ObjectCheck = enum {
    /// Each object is present as a directory.
    presence,
    /// Each object is present and its content matches its hash.
    content,
};

/// Point the profile's `current` at `gen-<number>`, an existing generation
/// (§15.10). The generation must be a real directory with a readable
/// manifest whose store objects are all present: a generation outside the
/// retention window may have lost them to `mere store clean` (§12).
/// Returns false when `gen-<number>` is already the active realization,
/// and changes nothing then.
pub fn activateGeneration(
    ctx: *Context,
    managed: Managed,
    store_root: []const u8,
    profile_dir: []const u8,
    number: u32,
    check: ObjectCheck,
) ActivateError!bool {
    const io = path.currentIo();
    var gen_dir = try openManagedGeneration(ctx, managed, profile_dir, number);
    defer gen_dir.close(io);
    if (managed.current == number) return false;

    const gen_path = try generation.getGenerationPath(ctx.allocator, profile_dir, number);
    defer ctx.allocator.free(gen_path);
    var manifest = generation.readManifestAt(ctx, store_root, gen_dir, gen_path) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.PermissionDenied => error.PermissionDenied,
        error.FileSystem => error.FileSystem,
        error.GenerationNotFound => ctx.failFmt(error.InvalidInput, profile_dir, "gen-{d} has no {s}", .{ number, generation.MANIFEST_FILENAME }),
        else => ctx.remap(err, error.InvalidInput),
    };
    defer manifest.deinit();
    try requireObjects(ctx, &manifest, store_root, profile_dir, number, check);

    try publishCurrent(ctx, managed.dir, profile_dir, number);
    return true;
}

/// Fail unless every store object `manifest` names is present in the
/// store, and with `.content` matches its hash. Objects are opened as
/// entries of the store directory, never by a path the manifest could
/// steer elsewhere.
fn requireObjects(
    ctx: *Context,
    manifest: *const generation.GenerationManifest,
    store_root: []const u8,
    profile_dir: []const u8,
    number: u32,
    check: ObjectCheck,
) ActivateError!void {
    const io = path.currentIo();
    var store_dir = std.Io.Dir.openDirAbsolute(io, store_root, .{}) catch |err|
        return fsFailure(ctx, err, store_root, "open the store", .{});
    defer store_dir.close(io);

    for (manifest.packages.items) |pkg| {
        const name = storeEntryName(store_root, pkg.store_path) orelse
            return ctx.failFmt(error.InvalidInput, profile_dir, "gen-{d}/{s} names an invalid store object for {s}", .{ number, generation.MANIFEST_FILENAME, pkg.name });
        var object = store_dir.openDir(io, name, .{ .follow_symlinks = false }) catch |err| return switch (err) {
            error.FileNotFound => ctx.failWith(error.FileSystem, .{
                .subject = pkg.store_path,
                .hint = "activate a generation whose packages are still in the store",
            }, "gen-{d} needs {s}, which is no longer in the store", .{ number, pkg.name }),
            error.NotDir, error.SymLinkLoop => ctx.failFmt(error.FileSystem, pkg.store_path, "gen-{d} needs {s}, but the store holds something other than its object directory", .{ number, pkg.name }),
            else => fsFailure(ctx, err, pkg.store_path, "open the store object", .{}),
        };
        object.close(io);
        if (check == .content) {
            _ = store.verifyObjectContent(ctx, pkg.store_path, pkg.content_hash) catch |err| return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                error.PermissionDenied => error.PermissionDenied,
                error.CorruptData => error.CorruptData,
                error.InvalidInput => error.InvalidInput,
                error.FileSystem => error.FileSystem,
                // verifyObjectContent records the errors above itself.
                else => ctx.failFmt(error.FileSystem, pkg.store_path, "failed to verify {s}'s store object: {s}", .{ pkg.name, @errorName(err) }),
            };
        }
    }
}

/// The store directory entry `store_path` names, when it is one entry of
/// `store_root`.
fn storeEntryName(store_root: []const u8, store_path: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, store_path, store_root)) return null;
    const rest = store_path[store_root.len..];
    if (rest.len < 2 or rest[0] != '/') return null;
    const name = rest[1..];
    if (std.mem.findScalar(u8, name, '/') != null) return null;
    if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return null;
    return name;
}

fn openManagedGeneration(ctx: *Context, managed: Managed, profile_dir: []const u8, number: u32) ManageError!std.Io.Dir {
    return openGeneration(managed.dir, number) catch |err| return switch (err) {
        error.FileNotFound => ctx.failFmt(error.GenerationNotFound, profile_dir, "the profile has no gen-{d}", .{number}),
        error.NotDir, error.SymLinkLoop => ctx.failFmt(error.InvalidInput, profile_dir, "gen-{d} is not a generation directory", .{number}),
        else => fsFailure(ctx, err, profile_dir, "open gen-{d}", .{number}),
    };
}

fn writeMarker(ctx: *Context, gen_dir: std.Io.Dir, profile_dir: []const u8, name: []const u8, text: []const u8) ManageError!void {
    const io = path.currentIo();
    var file = gen_dir.createFile(io, name, .{}) catch |err|
        return fsFailure(ctx, err, profile_dir, "write {s}", .{name});
    defer file.close(io);
    file.writeStreamingAll(io, text) catch |err|
        return fsFailure(ctx, err, profile_dir, "write {s}", .{name});
}

/// One generation as `mere store generation list` reports it.
pub const GenerationState = struct {
    number: u32,
    /// The active realization (rules 1, 3 and 4 of §15.3.1).
    active: bool,
    /// In the set `mere store clean` takes roots from.
    rooted: bool,
    /// Holds a keep marker.
    kept: bool,
};

/// The generations of the profile open as `dir`, ascending. A broken
/// profile lists its generations with none active, so they can still be
/// seen. Caller frees.
pub fn generationStates(ctx: *Context, store_root: []const u8, dir: std.Io.Dir, profile_dir: []const u8) Error![]GenerationState {
    const allocator = ctx.allocator;
    var kept = try retention(ctx, store_root, dir, profile_dir, @import("gcroots.zig").DEFAULT_RETENTION_COUNT);
    defer kept.deinit(allocator);
    const active: ?u32 = switch (try resolveIn(ctx, store_root, dir, profile_dir)) {
        .realization => |r| r.generation,
        else => null,
    };
    const states = allocator.alloc(GenerationState, kept.all.len) catch return error.OutOfMemory;
    errdefer allocator.free(states);
    for (kept.all, states) |number, *state| state.* = .{
        .number = number,
        .active = active == number,
        .rooted = kept.keeps(number),
        .kept = try hasKeepMarker(ctx, dir, profile_dir, number),
    };
    return states;
}

/// prepareForChange for the profile open as `dir`, as openProfile opens it;
/// `profile_dir` only names it in records.
pub fn prepareIn(ctx: *Context, store_root: []const u8, dir: std.Io.Dir, profile_dir: []const u8) PrepareError!Prepared {
    const adopted = try finishAdoption(ctx, dir, profile_dir);

    const active = try resolveIn(ctx, store_root, dir, profile_dir);
    const current: u32 = switch (active) {
        .none => return .{ .current = null, .adopted = adopted },
        .broken => |why| return ctx.failFmt(error.InvalidInput, profile_dir, "profile is broken: {s}", .{why.describe()}),
        .realization => |r| switch (r.rule) {
            .current => r.generation.?,
            .single_root => try renameRootToNextGeneration(ctx, dir, profile_dir),
            .interrupted_conversion, .only_generation => r.generation.?,
        },
    };
    if (active.realization.rule != .current) try publishCurrent(ctx, dir, profile_dir, current);

    if (try entryKind(ctx, dir, profile_dir, ROOT_NAME) == .directory) {
        // Only an older release changing a converted profile leaves a
        // real root/ beside `current`: adopt it as the newest generation.
        return .{ .current = try adopt(ctx, dir, profile_dir), .adopted = true };
    }
    try ensureCompatLink(ctx, dir, profile_dir);
    return .{ .current = current, .adopted = adopted };
}

/// Point `current` at `gen-<number>`, durably.
pub fn publishCurrent(ctx: *Context, dir: std.Io.Dir, profile_dir: []const u8, number: u32) PrepareError!void {
    const name = ctx.allocator.print(generation.GENERATION_PREFIX ++ "{d}", .{number}) catch return error.OutOfMemory;
    defer ctx.allocator.free(name);
    publish.replaceSymlink(ctx, dir, name, generation.CURRENT_SYMLINK, try linkOptions(ctx, dir, profile_dir)) catch |err| {
        if (err == error.PublishedNotDurable) {
            return ctx.failFmt(error.FileSystem, profile_dir, "current points at {s}, but the change could not be made durable; rerun to make it so", .{name});
        }
        return ctx.failFmt(mapPublishError(err), profile_dir, "failed to point current at {s}: {s}", .{ name, @errorName(err) });
    };
}

/// Whether `current` names `gen-<number>`, as far as can be read.
fn currentNames(dir: std.Io.Dir, number: u32) bool {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const len = dir.readLink(path.currentIo(), generation.CURRENT_SYMLINK, &buf) catch return false;
    return generation.parseGenerationNumber(buf[0..len]) == number;
}

/// Whether `current` may name `gen-<number>`: true when it does, and when
/// it cannot be read, so a caller deciding whether a generation was
/// published never removes one that is.
pub fn currentMayName(dir: std.Io.Dir, number: u32) bool {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const len = dir.readLink(path.currentIo(), generation.CURRENT_SYMLINK, &buf) catch |err| return err != error.FileNotFound;
    return generation.parseGenerationNumber(buf[0..len]) == number;
}

/// Create `root -> current` unless it is already there. A real `root/`
/// directory is left for adoption; any other entry named `root` is
/// replaced.
pub fn ensureCompatLink(ctx: *Context, dir: std.Io.Dir, profile_dir: []const u8) PrepareError!void {
    const io = path.currentIo();
    if (try entryKind(ctx, dir, profile_dir, ROOT_NAME)) |kind| switch (kind) {
        .directory => return,
        .sym_link => {
            var buf: [std.fs.max_path_bytes]u8 = undefined;
            const len = dir.readLink(io, ROOT_NAME, &buf) catch |err|
                return fsFailure(ctx, err, profile_dir, "read the root compatibility link", .{});
            if (std.mem.eql(u8, buf[0..len], COMPAT_TARGET)) return;
        },
        else => {},
    };
    publish.replaceSymlink(ctx, dir, COMPAT_TARGET, ROOT_NAME, try linkOptions(ctx, dir, profile_dir)) catch |err|
        return ctx.failFmt(mapPublishError(err), profile_dir, "failed to create the root compatibility link: {s}", .{@errorName(err)});
}

/// Options giving a link created in the profile the directory's owner,
/// when that is not this process's user (§15.3.1).
fn linkOptions(ctx: *Context, dir: std.Io.Dir, profile_dir: []const u8) PrepareError!publish.SymlinkOptions {
    return .{ .owner = try foreignOwner(ctx, dir, profile_dir) };
}

/// The owner of `dir` when this process runs as root and the directory
/// belongs to another user. Only root can give an entry away; another
/// user able to write the directory creates entries as before.
pub fn foreignOwner(ctx: *Context, dir: std.Io.Dir, profile_dir: []const u8) Error!?publish.Owner {
    if (std.os.linux.geteuid() != 0) return null;
    const owner = try ownerOf(ctx, dir, profile_dir);
    if (owner.uid == 0) return null;
    return owner;
}

/// The user and group that own `dir`.
fn ownerOf(ctx: *Context, dir: std.Io.Dir, profile_dir: []const u8) Error!publish.Owner {
    const linux = std.os.linux;
    var stx: linux.Statx = undefined;
    const rc = linux.statx(dir.handle, "", @bitCast(@as(u32, linux.AT.EMPTY_PATH)), .{ .UID = true, .GID = true }, &stx);
    switch (linux.errno(rc)) {
        .SUCCESS => {},
        .NOMEM => return error.OutOfMemory,
        .ACCES => return fsFailure(ctx, error.AccessDenied, profile_dir, "read the profile directory's owner", .{}),
        .PERM => return fsFailure(ctx, error.PermissionDenied, profile_dir, "read the profile directory's owner", .{}),
        else => |errno| return ctx.failFmt(error.FileSystem, profile_dir, "failed to read the profile directory's owner ({s})", .{errors.errnoName(errno)}),
    }
    if (!stx.mask.UID or !stx.mask.GID) return ctx.fail(error.FileSystem, profile_dir, "the file system does not say who owns the profile directory");
    return .{ .uid = stx.uid, .gid = stx.gid };
}

/// The number after the highest generation in the profile.
fn nextGeneration(ctx: *Context, dir: std.Io.Dir, profile_dir: []const u8) PrepareError!u32 {
    const all = try listGenerationsIn(ctx, dir, profile_dir);
    defer ctx.allocator.free(all);
    const highest = if (all.len == 0) 0 else all[all.len - 1];
    if (highest == std.math.maxInt(u32)) return ctx.fail(error.FileSystem, profile_dir, "no generation number is left");
    return highest + 1;
}

/// Rename `root/` to the next generation, refusing to replace one, and
/// return its number. The rename keeps the directory's owner.
fn renameRootToNextGeneration(ctx: *Context, dir: std.Io.Dir, profile_dir: []const u8) PrepareError!u32 {
    const number = try nextGeneration(ctx, dir, profile_dir);
    try renameRootTo(ctx, dir, profile_dir, number);
    return number;
}

fn renameRootTo(ctx: *Context, dir: std.Io.Dir, profile_dir: []const u8, number: u32) PrepareError!void {
    var buf: [generation_name_max]u8 = undefined;
    const name = generationName(&buf, number);
    const outcome = publish.renameWithin(ctx, dir, ROOT_NAME, name, .{}) catch |err| {
        if (err == error.PublishedNotDurable) {
            return ctx.failFmt(error.FileSystem, profile_dir, "renamed the profile root to {s}, but the change could not be made durable; rerun to make it so", .{name});
        }
        return ctx.failFmt(mapPublishError(err), profile_dir, "failed to rename the profile root to {s}: {s}", .{ name, @errorName(err) });
    };
    if (outcome == .exists) return ctx.failFmt(error.FileSystem, profile_dir, "{s} already exists", .{name});
}

/// Adopt a real `root/` directory beside `current`, recording the intent
/// first so an interruption is finished by finishAdoption. Returns the
/// adopted generation, now current.
fn adopt(ctx: *Context, dir: std.Io.Dir, profile_dir: []const u8) PrepareError!u32 {
    const number = try nextGeneration(ctx, dir, profile_dir);
    var buf: [generation_name_max]u8 = undefined;
    const name = generationName(&buf, number);
    // A stale record would already have been finished or removed.
    publish.replaceSymlink(ctx, dir, name, ADOPTING_NAME, try linkOptions(ctx, dir, profile_dir)) catch |err|
        return ctx.failFmt(mapPublishError(err), profile_dir, "failed to record the adoption: {s}", .{@errorName(err)});
    try renameRootTo(ctx, dir, profile_dir, number);
    try publishCurrent(ctx, dir, profile_dir, number);
    try removeAdoptionRecord(ctx, dir, profile_dir);
    try ensureCompatLink(ctx, dir, profile_dir);
    return number;
}

/// Finish an adoption an interruption left recorded in `.adopting`.
/// Returns whether `current` was moved.
fn finishAdoption(ctx: *Context, dir: std.Io.Dir, profile_dir: []const u8) PrepareError!bool {
    const io = path.currentIo();
    const kind = try entryKind(ctx, dir, profile_dir, ADOPTING_NAME) orelse return false;
    if (kind != .sym_link) return ctx.fail(error.InvalidInput, profile_dir, "profile is broken: its '.adopting' is not a link to a generation");
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const len = dir.readLink(io, ADOPTING_NAME, &buf) catch |err|
        return fsFailure(ctx, err, profile_dir, "read the adoption record", .{});
    const number = generation.parseGenerationNumber(buf[0..len]) orelse
        return ctx.fail(error.InvalidInput, profile_dir, "profile is broken: its '.adopting' is not a link to a generation");

    var moved = false;
    if (try entryKind(ctx, dir, profile_dir, buf[0..len]) == .directory) {
        // An earlier attempt may have switched `current` already and only
        // failed to remove the record.
        if (!currentNames(dir, number)) {
            try publishCurrent(ctx, dir, profile_dir, number);
            moved = true;
        }
    } else if (try entryKind(ctx, dir, profile_dir, ROOT_NAME) == .directory) {
        try renameRootTo(ctx, dir, profile_dir, number);
        try publishCurrent(ctx, dir, profile_dir, number);
        moved = true;
    }
    try removeAdoptionRecord(ctx, dir, profile_dir);
    return moved;
}

fn removeAdoptionRecord(ctx: *Context, dir: std.Io.Dir, profile_dir: []const u8) PrepareError!void {
    dir.deleteFile(path.currentIo(), ADOPTING_NAME) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return fsFailure(ctx, err, profile_dir, "remove the adoption record", .{}),
    };
    // A record that reappeared after power loss would move `current` back.
    publish.syncDir(dir) catch |err|
        return ctx.failFmt(mapPublishError(err), profile_dir, "failed to persist the end of an adoption: {s}", .{@errorName(err)});
}

fn mapPublishError(err: publish.Error) Error {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.AccessDenied => error.PermissionDenied,
        else => error.FileSystem,
    };
}

const generation_name_max = generation.GENERATION_PREFIX.len + 10;

fn generationName(buf: *[generation_name_max]u8, number: u32) []const u8 {
    return std.mem.print(buf, generation.GENERATION_PREFIX ++ "{d}", .{number}) catch unreachable;
}

/// The profile's generations, ascending: real directories named exactly
/// `gen-<N>`. Caller frees.
pub fn listGenerationsIn(ctx: *Context, dir: std.Io.Dir, profile_dir: []const u8) Error![]u32 {
    const allocator = ctx.allocator;
    const io = path.currentIo();
    var numbers: std.ArrayList(u32) = .empty;
    errdefer numbers.deinit(allocator);
    var iter = dir.iterate();
    while (iter.next(io) catch |err| return fsFailure(ctx, err, profile_dir, "list the profile", .{})) |entry| {
        if (entry.kind != .directory) continue;
        const number = generation.parseGenerationNumber(entry.name) orelse continue;
        numbers.append(allocator, number) catch return error.OutOfMemory;
    }
    std.mem.sort(u32, numbers.items, {}, std.sort.asc(u32));
    return numbers.toOwnedSlice(allocator) catch error.OutOfMemory;
}

/// Open `gen-<number>` in the profile without following a link. Fails as
/// NotDir or SymLinkLoop for anything but a real directory.
pub fn openGeneration(dir: std.Io.Dir, number: u32) std.Io.Dir.OpenError!std.Io.Dir {
    var buf: [generation_name_max]u8 = undefined;
    return dir.openDir(path.currentIo(), generationName(&buf, number), .{ .follow_symlinks = false });
}

/// Read `gen-<number>`'s manifest relative to the profile open as `dir`,
/// following no link (generation.readManifestAt); `profile_dir` only names
/// it in records.
pub fn readGenerationManifest(
    ctx: *Context,
    store_root: []const u8,
    dir: std.Io.Dir,
    profile_dir: []const u8,
    number: u32,
) generation.GenerationError!generation.GenerationManifest {
    var buf: [generation_name_max]u8 = undefined;
    return readRealizationManifest(ctx, store_root, dir, profile_dir, generationName(&buf, number));
}

/// Read the manifest of a real `root/` directory, as readGenerationManifest.
pub fn readRootManifest(
    ctx: *Context,
    store_root: []const u8,
    dir: std.Io.Dir,
    profile_dir: []const u8,
) generation.GenerationError!generation.GenerationManifest {
    return readRealizationManifest(ctx, store_root, dir, profile_dir, ROOT_NAME);
}

fn readRealizationManifest(
    ctx: *Context,
    store_root: []const u8,
    dir: std.Io.Dir,
    profile_dir: []const u8,
    name: []const u8,
) generation.GenerationError!generation.GenerationManifest {
    var realization = dir.openDir(path.currentIo(), name, .{ .follow_symlinks = false }) catch |err| return switch (err) {
        error.FileNotFound => ctx.failFmt(error.GenerationNotFound, profile_dir, "it has no {s}", .{name}),
        error.NotDir, error.SymLinkLoop => ctx.failFmt(error.UnsafeManifest, profile_dir, "{s} is not a directory", .{name}),
        else => fsFailure(ctx, err, profile_dir, "open {s}", .{name}),
    };
    defer realization.close(path.currentIo());
    const realization_dir = try std.fs.path.join(ctx.allocator, &.{ profile_dir, name });
    defer ctx.allocator.free(realization_dir);
    return generation.readManifestAt(ctx, store_root, realization, realization_dir);
}

/// How the retention policy (§12) applies to one named profile.
pub const Retention = struct {
    /// Every generation, ascending.
    all: []u32,
    /// The generations whose manifests are roots, ascending: the kept set
    /// when `prunable`, otherwise every generation.
    rooted: []u32,
    /// Whether a real `root/` directory is also a root: a single-root
    /// profile, or an older release's change awaiting adoption.
    root_dir: bool,
    /// Whether generations outside `rooted` may be removed. False for a
    /// profile that is broken, not yet converted, or mid-adoption: all of
    /// its generations are roots until it is converted.
    prunable: bool,
    /// Whether the profile needs converting or adopting, which prepareIn
    /// does.
    needs_conversion: bool,
    /// Whether a converted profile lacks its compatibility link, which
    /// prepareIn creates.
    needs_link: bool,
    /// Set when the profile is broken.
    broken: ?Broken,

    pub fn deinit(self: *Retention, allocator: std.mem.Allocator) void {
        allocator.free(self.all);
        allocator.free(self.rooted);
    }

    pub fn keeps(self: Retention, number: u32) bool {
        return std.mem.indexOfScalar(u32, self.rooted, number) != null;
    }
};

/// Apply the retention policy to the profile open as `dir`: its active
/// generation, its last `keep_count` generations, and those with a `.keep`
/// marker are kept (§12).
pub fn retention(ctx: *Context, store_root: []const u8, dir: std.Io.Dir, profile_dir: []const u8, keep_count: u32) Error!Retention {
    const allocator = ctx.allocator;
    const all = try listGenerationsIn(ctx, dir, profile_dir);
    errdefer allocator.free(all);
    const root_dir = try entryKind(ctx, dir, profile_dir, ROOT_NAME) == .directory;
    const adopting = try entryKind(ctx, dir, profile_dir, ADOPTING_NAME) != null;
    const active = try resolveIn(ctx, store_root, dir, profile_dir);

    const current: ?u32 = switch (active) {
        .realization => |r| if (r.rule == .current and !root_dir and !adopting) r.generation.? else null,
        else => null,
    };
    const broken: ?Broken = switch (active) {
        .broken => |why| why,
        else => null,
    };
    const cur = current orelse {
        const rooted = allocator.dupe(u32, all) catch return error.OutOfMemory;
        return .{
            .all = all,
            .rooted = rooted,
            .root_dir = root_dir,
            .prunable = false,
            .needs_conversion = broken == null and active != .none,
            .needs_link = false,
            .broken = broken,
        };
    };

    var kept: std.ArrayList(u32) = .empty;
    errdefer kept.deinit(allocator);
    const window_start = all.len -| @as(usize, keep_count);
    for (all, 0..) |number, i| {
        if (number == cur or i >= window_start or try hasKeepMarker(ctx, dir, profile_dir, number)) {
            kept.append(allocator, number) catch return error.OutOfMemory;
        }
    }
    const rooted = kept.toOwnedSlice(allocator) catch return error.OutOfMemory;
    return .{
        .all = all,
        .rooted = rooted,
        .root_dir = false,
        .prunable = true,
        .needs_conversion = false,
        .needs_link = !try compatLinkPresent(ctx, dir, profile_dir),
        .broken = null,
    };
}

fn compatLinkPresent(ctx: *Context, dir: std.Io.Dir, profile_dir: []const u8) Error!bool {
    if (try entryKind(ctx, dir, profile_dir, ROOT_NAME) != .sym_link) return false;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const len = dir.readLink(path.currentIo(), ROOT_NAME, &buf) catch |err| return fsFailure(ctx, err, profile_dir, "read the root compatibility link", .{});
    return std.mem.eql(u8, buf[0..len], COMPAT_TARGET);
}

/// Whether `gen-<number>` holds a `.keep` marker, of any kind: keeping a
/// generation too many is safe. An entry that is no longer a real
/// directory holds none; removing it only unlinks it.
fn hasKeepMarker(ctx: *Context, dir: std.Io.Dir, profile_dir: []const u8, number: u32) Error!bool {
    var gen_dir = openGeneration(dir, number) catch |err| return switch (err) {
        error.FileNotFound, error.NotDir, error.SymLinkLoop => false,
        else => fsFailure(ctx, err, profile_dir, "open gen-{d}", .{number}),
    };
    defer gen_dir.close(path.currentIo());
    _ = gen_dir.statFile(path.currentIo(), KEEP_MARKER, .{ .follow_symlinks = false }) catch |err| return switch (err) {
        error.FileNotFound => false,
        else => fsFailure(ctx, err, profile_dir, "inspect gen-{d}/{s}", .{ number, KEEP_MARKER }),
    };
    return true;
}

const KEEP_MARKER = @import("gcroots.zig").KEEP_MARKER;
const KEEP_NOTE = @import("gcroots.zig").KEEP_NOTE;

/// Remove `gen-<number>` from the profile, following no link.
pub fn removeGeneration(ctx: *Context, dir: std.Io.Dir, profile_dir: []const u8, number: u32) Error!void {
    var buf: [generation_name_max]u8 = undefined;
    dir.deleteTree(path.currentIo(), generationName(&buf, number)) catch |err| return fsFailure(ctx, err, profile_dir, "delete gen-{d}", .{number});
}

/// Remove what interrupted work left in the profile: a generation's
/// `gen-<N>.staging` directory, a temporary link or file from an
/// interrupted publication, and an older release's `.root-new-<nonce>`
/// staging directory. Only called with the store lock held, so nothing is
/// still being written. Returns how many entries were removed.
pub fn removeLeftovers(ctx: *Context, dir: std.Io.Dir, profile_dir: []const u8) Error!usize {
    const allocator = ctx.allocator;
    const io = path.currentIo();
    var names: std.ArrayList([]u8) = .empty;
    defer {
        for (names.items) |name| allocator.free(name);
        names.deinit(allocator);
    }
    var iter = dir.iterate();
    while (iter.next(io) catch |err| return fsFailure(ctx, err, profile_dir, "list the profile", .{})) |entry| {
        if (!isLeftover(entry.name)) continue;
        const name = allocator.dupe(u8, entry.name) catch return error.OutOfMemory;
        names.append(allocator, name) catch {
            allocator.free(name);
            return error.OutOfMemory;
        };
    }
    for (names.items) |name| dir.deleteTree(io, name) catch |err| return fsFailure(ctx, err, profile_dir, "remove {s}", .{name});
    return names.items.len;
}

fn isLeftover(name: []const u8) bool {
    if (publish.isTempName(name)) return true;
    if (std.mem.startsWith(u8, name, ".root-new-")) return true;
    if (std.mem.eql(u8, name, ".current-new")) return true;
    const staging = ".staging";
    if (std.mem.endsWith(u8, name, staging)) {
        return generation.parseGenerationNumber(name[0 .. name.len - staging.len]) != null;
    }
    return false;
}

/// The kind of the entry `name` in `dir`, not following a symlink, or null
/// when there is none.
fn entryKind(ctx: *Context, dir: std.Io.Dir, profile_dir: []const u8, name: []const u8) Error!?std.Io.File.Kind {
    const stat = dir.statFile(path.currentIo(), name, .{ .follow_symlinks = false }) catch |err| return switch (err) {
        error.FileNotFound, error.NotDir => null,
        else => fsFailure(ctx, err, profile_dir, "inspect {s}", .{name}),
    };
    return stat.kind;
}

/// The Error for a failed operation on `subject`, recording what was being
/// done and why it failed.
fn fsFailure(ctx: *Context, err: anyerror, subject: []const u8, comptime doing: []const u8, args: anytype) Error {
    const failure = mapFsError(err);
    if (failure == error.OutOfMemory) return failure;
    return ctx.failFmt(failure, subject, "failed to " ++ doing ++ " ({s})", args ++ .{@errorName(err)});
}

fn mapFsError(err: anyerror) Error {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.AccessDenied, error.PermissionDenied => error.PermissionDenied,
        else => error.FileSystem,
    };
}

const testing = std.testing;
const th = @import("test_helpers.zig");

const Fixture = struct {
    env: *th.TestEnv,
    store_root: []u8,
    profile_dir: []u8,

    fn init() !Fixture {
        const env = try th.createTestEnv();
        errdefer {
            env.cleanup();
            testing.allocator.destroy(env);
        }
        const a = env.ctx.allocator;
        const store_root = try std.fs.path.join(a, &.{ env.path, "mere", "store" });
        errdefer a.free(store_root);
        const profile_dir = try std.fs.path.join(a, &.{ env.path, "mere", "profiles", "dev" });
        errdefer a.free(profile_dir);
        try path.ensureDirExists(store_root);
        try path.ensureDirExists(profile_dir);
        return .{ .env = env, .store_root = store_root, .profile_dir = profile_dir };
    }

    fn deinit(self: *Fixture) void {
        const a = self.env.ctx.allocator;
        a.free(self.store_root);
        a.free(self.profile_dir);
        self.env.cleanup();
        testing.allocator.destroy(self.env);
    }

    /// Make `name` a realization directory whose manifest carries
    /// `generation_number`, or none.
    fn realization(self: *Fixture, name: []const u8, generation_number: ?u32) !void {
        const a = self.env.ctx.allocator;
        const dir_path = try std.fs.path.join(a, &.{ self.profile_dir, name });
        defer a.free(dir_path);
        try path.ensureDirExists(dir_path);
        var manifest = generation.GenerationManifest.initRoot(a);
        defer manifest.deinit();
        manifest.generation = generation_number;
        try generation.writeManifest(&self.env.ctx, dir_path, &manifest);
    }

    fn link(self: *Fixture, name: []const u8, target: []const u8) !void {
        const io = path.currentIo();
        var dir = try std.Io.Dir.openDirAbsolute(io, self.profile_dir, .{});
        defer dir.close(io);
        try dir.symLink(io, target, name, .{});
    }

    fn resolve(self: *Fixture) !Active {
        return resolveUnlocked(&self.env.ctx, self.store_root, self.profile_dir);
    }
};

fn expectRealization(active: Active, rule: Rule, number: ?u32) !void {
    try testing.expect(active == .realization);
    try testing.expectEqual(rule, active.realization.rule);
    try testing.expectEqual(number, active.realization.generation);
}

test "a missing or empty profile has nothing installed" {
    var f = try Fixture.init();
    defer f.deinit();
    try testing.expect((try f.resolve()) == .none);
    const a = f.env.ctx.allocator;
    const missing = try std.fs.path.join(a, &.{ f.env.path, "mere", "profiles", "absent" });
    defer a.free(missing);
    try testing.expect((try resolveUnlocked(&f.env.ctx, f.store_root, missing)) == .none);
}

test "rule 1: current names the realization, and root beside it is ignored" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.realization("gen-1", 1);
    try f.realization("gen-2", 2);
    try f.realization("root", null);
    try f.link("current", "gen-1");
    try expectRealization(try f.resolve(), .current, 1);
}

test "rule 1: a current that is not a link to a generation directory is broken" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.realization("gen-1", 1);
    try f.link("gen-2", "gen-1");
    try f.link("current", "gen-2");
    try testing.expectEqual(Active{ .broken = .invalid_current }, try f.resolve());
}

test "rule 1: a current outside the profile is broken" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.realization("gen-1", 1);
    try f.link("current", "/tmp");
    try testing.expectEqual(Active{ .broken = .invalid_current }, try f.resolve());
}

test "rule 2: a real root directory is the single-root layout" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.realization("root", null);
    const active = try f.resolve();
    try expectRealization(active, .single_root, null);
    const a = f.env.ctx.allocator;
    const dir_path = try active.realization.dirPath(a, f.profile_dir);
    defer a.free(dir_path);
    try testing.expect(std.mem.endsWith(u8, dir_path, "/dev/root"));
}

test "rule 2: a root symlink is never a realization" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.realization("gen-1", 1);
    try f.link("root", "gen-1");
    // Not rule 2; rule 4 then selects the only generation.
    try expectRealization(try f.resolve(), .only_generation, 1);
}

test "rule 3: an interrupted conversion's generation is selected when highest" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.realization("gen-1", 1);
    try f.realization("gen-2", null);
    try expectRealization(try f.resolve(), .interrupted_conversion, 2);
}

test "rule 3 does not apply below a higher generation" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.realization("gen-1", null);
    try f.realization("gen-2", 2);
    try testing.expectEqual(Active{ .broken = .lost_current }, try f.resolve());
}

test "rule 4: the only generation, from an interrupted first publish" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.realization("gen-1", 1);
    try f.realization("gen-2.staging", 2);
    try expectRealization(try f.resolve(), .only_generation, 1);
}

test "resolve reads a broken profile again under the store lock and releases it" {
    var f = try Fixture.init();
    defer f.deinit();
    const ctx = &f.env.ctx;
    try f.link("current", "elsewhere");

    try testing.expectEqual(@as(u32, 0), ctx.store_lock_depth);
    try testing.expectEqual(Active{ .broken = .invalid_current }, try resolve(ctx, f.store_root, f.profile_dir));
    try testing.expectEqual(@as(u32, 0), ctx.store_lock_depth);

    // With the lock already held, the first reading is final and the
    // lock is left as it was.
    try ctx.acquireStoreLock();
    defer ctx.releaseStoreLock();
    try testing.expectEqual(Active{ .broken = .invalid_current }, try resolve(ctx, f.store_root, f.profile_dir));
    try testing.expectEqual(@as(u32, 1), ctx.store_lock_depth);
}

test "activeRealization fails on a broken profile with a record naming why" {
    var f = try Fixture.init();
    defer f.deinit();
    const ctx = &f.env.ctx;
    try f.realization("gen-1", 1);
    try f.realization("gen-2", 2);

    try testing.expectError(error.InvalidInput, activeRealization(ctx, f.store_root, f.profile_dir));
    const record = ctx.getDiagnosticContext();
    try testing.expectEqualStrings(f.profile_dir, record.subject.?);
    try testing.expectEqualStrings("profile is broken: it has generations but no 'current'", record.details.?);
}

test "a change is refused unless its user owns the profile directory" {
    var f = try Fixture.init();
    defer f.deinit();
    const ctx = &f.env.ctx;
    const a = ctx.allocator;
    const io = path.currentIo();
    // A single-root profile, which a change would first convert.
    try f.realization("root", null);
    var dir = try openProfile(f.profile_dir);
    defer dir.close(io);
    const owner = (try ownerOf(ctx, dir, f.profile_dir)).uid;
    // Root is refused a user's profile like anyone else.
    const other: std.os.linux.uid_t = if (owner == 0) 1000 else 0;

    try testing.expectError(error.PermissionDenied, prepareForChangeAs(ctx, f.store_root, f.profile_dir, other));
    const record = ctx.getDiagnosticContext();
    try testing.expectEqualStrings(f.profile_dir, record.subject.?);
    const details = try a.print("the profile directory belongs to uid {d}; only its owner may change the profile", .{owner});
    defer a.free(details);
    try testing.expectEqualStrings(details, record.details.?);
    try testing.expectEqualStrings("run the command as the user who owns the profile directory", record.hint.?);

    // Nothing was converted: root/ is still the only entry.
    var it = dir.iterate();
    const only = (try it.next(io)).?;
    try testing.expectEqualStrings(ROOT_NAME, only.name);
    try testing.expectEqual(@as(?std.Io.Dir.Entry, null), try it.next(io));

    // Its owner converts it.
    const prepared = try prepareForChangeAs(ctx, f.store_root, f.profile_dir, owner);
    try testing.expectEqual(@as(?u32, 1), prepared.current);
}

test "prepareForChange creates a missing profile directory as its owner" {
    var f = try Fixture.init();
    defer f.deinit();
    const ctx = &f.env.ctx;
    const a = ctx.allocator;
    const fresh = try std.fs.path.join(a, &.{ f.env.path, "mere", "profiles", "fresh" });
    defer a.free(fresh);

    const prepared = try prepareForChange(ctx, f.store_root, fresh);
    try testing.expectEqual(@as(?u32, null), prepared.current);
    try testing.expect(!prepared.adopted);

    const io = path.currentIo();
    var dir = try openProfile(fresh);
    defer dir.close(io);
    try testing.expectEqual(std.os.linux.geteuid(), (try ownerOf(ctx, dir, fresh)).uid);
}

test "prepareForChange checks the owner of a profile directory it had to create" {
    var f = try Fixture.init();
    defer f.deinit();
    const ctx = &f.env.ctx;
    const a = ctx.allocator;
    const io = path.currentIo();
    const fresh = try std.fs.path.join(a, &.{ f.env.path, "mere", "profiles", "fresh" });
    defer a.free(fresh);
    // As if another user made the directory first: whoever creates it,
    // the change goes on only as its owner.
    const euid = std.os.linux.geteuid();
    const other: std.os.linux.uid_t = if (euid == 0) 1000 else 0;

    try testing.expectError(error.PermissionDenied, prepareForChangeAs(ctx, f.store_root, fresh, other));
    var dir = try openProfile(fresh);
    defer dir.close(io);
    var it = dir.iterate();
    try testing.expectEqual(@as(?std.Io.Dir.Entry, null), try it.next(io));
}

test "prepareForChange refuses a profile directory that is a link" {
    var f = try Fixture.init();
    defer f.deinit();
    const ctx = &f.env.ctx;
    const a = ctx.allocator;
    const io = path.currentIo();
    var profiles = try std.Io.Dir.openDirAbsolute(io, std.fs.path.dirname(f.profile_dir).?, .{});
    defer profiles.close(io);
    try profiles.symLink(io, "dev", "elsewhere", .{});
    const linked = try std.fs.path.join(a, &.{ f.env.path, "mere", "profiles", "elsewhere" });
    defer a.free(linked);

    try testing.expectError(error.FileSystem, prepareForChange(ctx, f.store_root, linked));
    try testing.expectEqualStrings("failed to open the profile (NotDir)", ctx.getDiagnosticContext().details.?);
    // Nothing was made in the directory the link names.
    var target = try openProfile(f.profile_dir);
    defer target.close(io);
    var it = target.iterate();
    try testing.expectEqual(@as(?std.Io.Dir.Entry, null), try it.next(io));
}

fn expectEntries(dir_path: []const u8, comptime names: []const []const u8) !void {
    const io = path.currentIo();
    var dir = try std.Io.Dir.openDirAbsolute(io, dir_path, .{ .iterate = true });
    defer dir.close(io);
    var count: usize = 0;
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        count += 1;
        for (names) |name| {
            if (std.mem.eql(u8, name, entry.name)) break;
        } else {
            std.debug.print("unexpected entry {s}\n", .{entry.name});
            return error.TestUnexpectedResult;
        }
    }
    try testing.expectEqual(names.len, count);
}

test "managing generations is refused unless its user owns the profile directory" {
    var f = try Fixture.init();
    defer f.deinit();
    const ctx = &f.env.ctx;
    try f.realization("gen-1", 1);
    try f.realization("gen-2", 2);
    try f.link("current", "gen-2");
    const euid = std.os.linux.geteuid();
    const other: std.os.linux.uid_t = if (euid == 0) 1000 else 0;

    try testing.expectError(error.PermissionDenied, openForManagementAs(ctx, f.store_root, f.profile_dir, other));
    try testing.expectEqualStrings("run the command as the user who owns the profile directory", ctx.getDiagnosticContext().hint.?);
    // Refused before anything was touched: not even the compatibility link.
    try expectEntries(f.profile_dir, &.{ "gen-1", "gen-2", "current" });
}

test "managing a missing profile fails as not found and creates nothing" {
    var f = try Fixture.init();
    defer f.deinit();
    const ctx = &f.env.ctx;
    const a = ctx.allocator;
    const absent = try std.fs.path.join(a, &.{ f.env.path, "mere", "profiles", "absent" });
    defer a.free(absent);
    try testing.expectError(error.ProfileNotFound, openForManagement(ctx, f.store_root, absent));
    try testing.expectError(error.FileNotFound, openProfile(absent));
}

test "keep and unkeep a named profile's generation" {
    var f = try Fixture.init();
    defer f.deinit();
    const ctx = &f.env.ctx;
    const a = ctx.allocator;
    for ([_]u32{ 1, 2, 3, 4 }) |n| {
        var buf: [generation_name_max]u8 = undefined;
        try f.realization(generationName(&buf, n), n);
    }
    try f.link("current", "gen-4");

    var managed = try openForManagement(ctx, f.store_root, f.profile_dir);
    defer managed.close();
    try keepGeneration(ctx, managed, f.profile_dir, 1, "known good");
    const note_path = try std.fs.path.join(a, &.{ f.profile_dir, "gen-1", KEEP_NOTE });
    defer a.free(note_path);
    const note = try std.Io.Dir.cwd().readFileAlloc(path.currentIo(), note_path, a, .limited(64));
    defer a.free(note);
    try testing.expectEqualStrings("known good", note);

    {
        const states = try generationStates(ctx, f.store_root, managed.dir, f.profile_dir);
        defer a.free(states);
        try testing.expectEqualSlices(GenerationState, &.{
            .{ .number = 1, .active = false, .rooted = true, .kept = true },
            .{ .number = 2, .active = false, .rooted = false, .kept = false },
            .{ .number = 3, .active = false, .rooted = true, .kept = false },
            .{ .number = 4, .active = true, .rooted = true, .kept = false },
        }, states);
    }

    try unkeepGeneration(ctx, managed, f.profile_dir, 1);
    try expectEntries(std.fs.path.dirname(note_path).?, &.{generation.MANIFEST_FILENAME});
    // Unkeeping twice is harmless; a generation that is not there is not.
    try unkeepGeneration(ctx, managed, f.profile_dir, 1);
    try testing.expectError(error.GenerationNotFound, keepGeneration(ctx, managed, f.profile_dir, 9, null));
    try testing.expectEqualStrings("the profile has no gen-9", ctx.getDiagnosticContext().details.?);
}

test "delete refuses the active generation, however it was found" {
    var f = try Fixture.init();
    defer f.deinit();
    const ctx = &f.env.ctx;
    // Rule 3: gen-2 is a root/ an interrupted conversion renamed.
    try f.realization("gen-1", 1);
    try f.realization("gen-2", null);

    var managed = try openForManagement(ctx, f.store_root, f.profile_dir);
    defer managed.close();
    // Preparing published current, so the active generation is final.
    try testing.expectEqual(@as(?u32, 2), managed.current);
    try testing.expectError(error.CannotDeleteActive, deleteGeneration(ctx, managed, f.profile_dir, 2));
    try testing.expectEqualStrings("gen-2 is the profile's current generation", ctx.getDiagnosticContext().details.?);

    try deleteGeneration(ctx, managed, f.profile_dir, 1);
    try expectEntries(f.profile_dir, &.{ "gen-2", "current", "root" });
    try testing.expectError(error.GenerationNotFound, deleteGeneration(ctx, managed, f.profile_dir, 1));
}

test "delete refuses the only generation of a profile that lost current" {
    var f = try Fixture.init();
    defer f.deinit();
    const ctx = &f.env.ctx;
    // Rule 4: a first publish interrupted before `current`.
    try f.realization("gen-1", 1);

    var managed = try openForManagement(ctx, f.store_root, f.profile_dir);
    defer managed.close();
    try testing.expectEqual(@as(?u32, 1), managed.current);
    try expectRealization(try f.resolve(), .current, 1);
    try testing.expectError(error.CannotDeleteActive, deleteGeneration(ctx, managed, f.profile_dir, 1));
    try expectEntries(f.profile_dir, &.{ "gen-1", "current", "root" });
}

test "delete refuses a link where a generation is expected" {
    var f = try Fixture.init();
    defer f.deinit();
    const ctx = &f.env.ctx;
    try f.realization("gen-1", 1);
    try f.link("current", "gen-1");
    try f.link("gen-2", "gen-1");

    var managed = try openForManagement(ctx, f.store_root, f.profile_dir);
    defer managed.close();
    try testing.expectError(error.InvalidInput, deleteGeneration(ctx, managed, f.profile_dir, 2));
    try expectEntries(f.profile_dir, &.{ "gen-1", "gen-2", "current", "root" });
}

const test_hash = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";

/// Make `gen-<number>` a generation whose manifest names one package,
/// `foo` 1.0, and put its store object in the store when `present`.
fn generationWithObject(f: *Fixture, number: u32, present: bool) !void {
    return generationWithHash(f, number, test_hash, present);
}

/// generationWithObject for the object whose content hash is `hash`.
fn generationWithHash(f: *Fixture, number: u32, hash: []const u8, present: bool) !void {
    const a = f.env.ctx.allocator;
    var buf: [generation_name_max]u8 = undefined;
    const dir_path = try std.fs.path.join(a, &.{ f.profile_dir, generationName(&buf, number) });
    defer a.free(dir_path);
    try path.ensureDirExists(dir_path);
    const object = try objectPath(f, hash);
    defer a.free(object);
    if (present) try path.ensureDirExists(object);
    var manifest = generation.GenerationManifest.init(a, number);
    defer manifest.deinit();
    try manifest.addPackage("foo", "1.0", 1, "x86_64", object, hash);
    try generation.writeManifest(&f.env.ctx, dir_path, &manifest);
}

fn objectPath(f: *Fixture, hash: []const u8) ![]u8 {
    const a = f.env.ctx.allocator;
    const name = try a.print("{s}-foo-1.0", .{hash});
    defer a.free(name);
    return std.fs.path.join(a, &.{ f.store_root, name });
}

test "activate switches a named profile's current to an existing generation" {
    var f = try Fixture.init();
    defer f.deinit();
    const ctx = &f.env.ctx;
    try generationWithObject(&f, 1, true);
    try f.realization("gen-2", 2);
    try f.link("current", "gen-2");

    var managed = try openForManagement(ctx, f.store_root, f.profile_dir);
    defer managed.close();
    try testing.expect(try activateGeneration(ctx, managed, f.store_root, f.profile_dir, 1, .presence));
    try expectRealization(try f.resolve(), .current, 1);
    // Every generation is kept; only the pointer moved.
    try expectEntries(f.profile_dir, &.{ "gen-1", "gen-2", "current", "root" });

    try testing.expectError(error.GenerationNotFound, activateGeneration(ctx, managed, f.store_root, f.profile_dir, 9, .presence));
    try testing.expectEqualStrings("the profile has no gen-9", ctx.getDiagnosticContext().details.?);
}

test "activating is refused unless its user owns the profile directory" {
    var f = try Fixture.init();
    defer f.deinit();
    const ctx = &f.env.ctx;
    try generationWithObject(&f, 1, true);
    try f.realization("gen-2", 2);
    try f.link("current", "gen-2");
    const euid = std.os.linux.geteuid();
    const other: std.os.linux.uid_t = if (euid == 0) 1000 else 0;

    // activateGeneration takes only a profile opened for management, which
    // only its owner can open.
    try testing.expectError(error.PermissionDenied, openForManagementAs(ctx, f.store_root, f.profile_dir, other));
    try expectRealization(try f.resolve(), .current, 2);
}

test "activating the active generation changes nothing" {
    var f = try Fixture.init();
    defer f.deinit();
    const ctx = &f.env.ctx;
    try f.realization("gen-1", 1);
    try f.link("current", "gen-1");

    var managed = try openForManagement(ctx, f.store_root, f.profile_dir);
    defer managed.close();
    try testing.expect(!try activateGeneration(ctx, managed, f.store_root, f.profile_dir, 1, .presence));
    try expectRealization(try f.resolve(), .current, 1);
}

test "activate refuses a generation whose store objects are gone" {
    var f = try Fixture.init();
    defer f.deinit();
    const ctx = &f.env.ctx;
    // As after `mere store clean` pruned an unkept generation's objects.
    try generationWithObject(&f, 1, false);
    try f.realization("gen-2", 2);
    try f.link("current", "gen-2");

    var managed = try openForManagement(ctx, f.store_root, f.profile_dir);
    defer managed.close();
    try testing.expectError(error.FileSystem, activateGeneration(ctx, managed, f.store_root, f.profile_dir, 1, .presence));
    const record = ctx.getDiagnosticContext();
    try testing.expectEqualStrings("gen-1 needs foo, which is no longer in the store", record.details.?);
    try testing.expectEqualStrings("activate a generation whose packages are still in the store", record.hint.?);
    try expectRealization(try f.resolve(), .current, 2);
}

test "activate refuses a generation without a manifest, or a link in its place" {
    var f = try Fixture.init();
    defer f.deinit();
    const ctx = &f.env.ctx;
    const a = ctx.allocator;
    try f.realization("gen-2", 2);
    try f.link("current", "gen-2");
    const bare = try std.fs.path.join(a, &.{ f.profile_dir, "gen-1" });
    defer a.free(bare);
    try path.ensureDirExists(bare);
    try f.link("gen-3", "gen-2");

    var managed = try openForManagement(ctx, f.store_root, f.profile_dir);
    defer managed.close();
    try testing.expectError(error.InvalidInput, activateGeneration(ctx, managed, f.store_root, f.profile_dir, 1, .presence));
    try testing.expectEqualStrings("gen-1 has no " ++ generation.MANIFEST_FILENAME, ctx.getDiagnosticContext().details.?);
    try testing.expectError(error.InvalidInput, activateGeneration(ctx, managed, f.store_root, f.profile_dir, 3, .presence));
    try testing.expectEqualStrings("gen-3 is not a generation directory", ctx.getDiagnosticContext().details.?);
    try expectRealization(try f.resolve(), .current, 2);
}

test "activate with a content check refuses an object that does not match" {
    var f = try Fixture.init();
    defer f.deinit();
    const ctx = &f.env.ctx;
    try generationWithObject(&f, 1, true);
    try f.realization("gen-2", 2);
    try f.link("current", "gen-2");

    var managed = try openForManagement(ctx, f.store_root, f.profile_dir);
    defer managed.close();
    // The object is an empty directory, so its content cannot match.
    try testing.expectError(error.CorruptData, activateGeneration(ctx, managed, f.store_root, f.profile_dir, 1, .content));
    try expectRealization(try f.resolve(), .current, 2);
}

test "activate with a content check accepts an object that matches" {
    var f = try Fixture.init();
    defer f.deinit();
    const ctx = &f.env.ctx;
    const a = ctx.allocator;
    const io = path.currentIo();
    // Build the object under a temporary name, then name it by its hash.
    const staging = try std.fs.path.join(a, &.{ f.store_root, "staging" });
    defer a.free(staging);
    var object_dir = try path.makePathAndOpenDir(staging);
    try object_dir.writeFile(io, .{ .sub_path = "tool", .data = "content" });
    object_dir.close(io);
    const hash = try @import("hash.zig").calculateStoreContentHash(a, staging, null);
    defer a.free(hash);
    const object = try objectPath(&f, hash);
    defer a.free(object);
    try std.Io.Dir.renameAbsolute(staging, object, io);

    try generationWithHash(&f, 1, hash, true);
    try f.realization("gen-2", 2);
    try f.link("current", "gen-2");

    var managed = try openForManagement(ctx, f.store_root, f.profile_dir);
    defer managed.close();
    try testing.expect(try activateGeneration(ctx, managed, f.store_root, f.profile_dir, 1, .content));
    try expectRealization(try f.resolve(), .current, 1);
}

test "activate refuses a store entry that is not an object directory" {
    var f = try Fixture.init();
    defer f.deinit();
    const ctx = &f.env.ctx;
    const a = ctx.allocator;
    const io = path.currentIo();
    try generationWithObject(&f, 1, false);
    try f.realization("gen-2", 2);
    try f.link("current", "gen-2");
    // A link in the store where gen-1's object should be.
    const object = try objectPath(&f, test_hash);
    defer a.free(object);
    try std.Io.Dir.symLinkAbsolute(io, f.profile_dir, object, .{});

    var managed = try openForManagement(ctx, f.store_root, f.profile_dir);
    defer managed.close();
    try testing.expectError(error.FileSystem, activateGeneration(ctx, managed, f.store_root, f.profile_dir, 1, .presence));
    try testing.expectEqualStrings("gen-1 needs foo, but the store holds something other than its object directory", ctx.getDiagnosticContext().details.?);
    try expectRealization(try f.resolve(), .current, 2);
}

test "storeEntryName accepts only one entry of the store" {
    try testing.expectEqualStrings("abc-foo-1", storeEntryName("/s", "/s/abc-foo-1").?);
    try testing.expectEqual(@as(?[]const u8, null), storeEntryName("/s", "/s/a/b"));
    try testing.expectEqual(@as(?[]const u8, null), storeEntryName("/s", "/s/.."));
    try testing.expectEqual(@as(?[]const u8, null), storeEntryName("/s", "/sx/a"));
    try testing.expectEqual(@as(?[]const u8, null), storeEntryName("/s", "/s/"));
    try testing.expectEqual(@as(?[]const u8, null), storeEntryName("/s", "/t/a"));
}

test "a broken profile lists its generations with none active" {
    var f = try Fixture.init();
    defer f.deinit();
    const a = f.env.ctx.allocator;
    try f.realization("gen-1", 1);
    try f.realization("gen-2", 2);
    var dir = try openProfile(f.profile_dir);
    defer dir.close(path.currentIo());
    const states = try generationStates(&f.env.ctx, f.store_root, dir, f.profile_dir);
    defer a.free(states);
    try testing.expectEqualSlices(GenerationState, &.{
        .{ .number = 1, .active = false, .rooted = true, .kept = false },
        .{ .number = 2, .active = false, .rooted = true, .kept = false },
    }, states);
}

test "rule 5: generations no rule selects are broken" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.realization("gen-1", 1);
    try f.realization("gen-2", 2);
    try testing.expectEqual(Active{ .broken = .lost_current }, try f.resolve());
}

test "a root/ is awaiting adoption only beside current" {
    var f = try Fixture.init();
    defer f.deinit();
    // The single-root layout: root/ is the realization.
    try f.realization(ROOT_NAME, null);
    try testing.expect(!try awaitingAdoption(&f.env.ctx, f.profile_dir));

    try f.realization("gen-1", 1);
    try f.link(generation.CURRENT_SYMLINK, "gen-1");
    try testing.expect(try awaitingAdoption(&f.env.ctx, f.profile_dir));
}

test "the compatibility link is not awaiting adoption" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.realization("gen-1", 1);
    try f.link(generation.CURRENT_SYMLINK, "gen-1");
    try f.link(ROOT_NAME, COMPAT_TARGET);
    try testing.expect(!try awaitingAdoption(&f.env.ctx, f.profile_dir));
    // A profile that does not exist holds nothing.
    const missing = try std.fs.path.join(testing.allocator, &.{ f.profile_dir, "missing" });
    defer testing.allocator.free(missing);
    try testing.expect(!try awaitingAdoption(&f.env.ctx, missing));
}

test "an interrupted adoption awaits until current names its generation" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.realization("gen-1", 1);
    try f.realization("gen-2", null);
    try f.link(generation.CURRENT_SYMLINK, "gen-1");
    try f.link(ADOPTING_NAME, "gen-2");
    try testing.expect(try awaitingAdoption(&f.env.ctx, f.profile_dir));

    // Switched, and only the record is left.
    var dir = try openProfile(f.profile_dir);
    defer dir.close(path.currentIo());
    try dir.deleteFile(path.currentIo(), generation.CURRENT_SYMLINK);
    try f.link(generation.CURRENT_SYMLINK, "gen-2");
    try testing.expect(!try awaitingAdoptionIn(&f.env.ctx, dir, f.profile_dir));

    // A record naming a generation that is not there, with no root/ left.
    try dir.deleteFile(path.currentIo(), ADOPTING_NAME);
    try f.link(ADOPTING_NAME, "gen-3");
    try testing.expect(!try awaitingAdoptionIn(&f.env.ctx, dir, f.profile_dir));
}

test "an adoption record without current holds nothing back" {
    var f = try Fixture.init();
    defer f.deinit();
    // Readers already use gen-1, the only generation (rule 4).
    try f.realization("gen-1", null);
    try f.link(ADOPTING_NAME, "gen-1");
    try testing.expect(!try awaitingAdoption(&f.env.ctx, f.profile_dir));
}

test "summarize fails as PermissionDenied on a profile it can open but not search" {
    if (std.os.linux.geteuid() == 0) return error.SkipZigTest;
    var f = try Fixture.init();
    defer f.deinit();
    try f.realization("gen-1", 1);
    try f.link(generation.CURRENT_SYMLINK, "gen-1");
    const io = path.currentIo();
    var dir = try std.Io.Dir.openDirAbsolute(io, f.profile_dir, .{});
    defer dir.close(io);
    try dir.setPermissions(io, .fromMode(0o444));
    defer dir.setPermissions(io, .fromMode(0o755)) catch {};
    try testing.expectError(error.PermissionDenied, summarize(&f.env.ctx, f.store_root, f.profile_dir));
    try errors.expectExplained(&f.env.ctx, error.PermissionDenied, .{ .subject = f.profile_dir, .details = "failed to inspect current (AccessDenied)" });
}

test "a manifest that may not be read is named by whatever needs it" {
    if (std.os.linux.geteuid() == 0) return error.SkipZigTest;
    var f = try Fixture.init();
    defer f.deinit();
    const ctx = &f.env.ctx;
    const io = path.currentIo();
    try f.realization("gen-1", 1);
    try f.realization("gen-2", 2);
    var dir = try openProfile(f.profile_dir);
    defer dir.close(io);
    var manifest = try dir.openFile(io, "gen-2/" ++ generation.MANIFEST_FILENAME, .{});
    defer manifest.close(io);
    try manifest.setPermissions(io, .fromMode(0));
    const expected: errors.Explanation = .{ .subject = "dev/gen-2/" ++ generation.MANIFEST_FILENAME, .details = "failed to open the generation manifest (AccessDenied)" };

    // Without a `current`, rule 3 reads the newest manifest.
    try testing.expectError(error.PermissionDenied, activeRealization(ctx, f.store_root, f.profile_dir));
    try errors.expectExplained(ctx, error.PermissionDenied, expected);
    ctx.resetDiagnostics();
    try testing.expectError(error.PermissionDenied, prepareIn(ctx, f.store_root, dir, f.profile_dir));
    try errors.expectExplained(ctx, error.PermissionDenied, expected);
    ctx.resetDiagnostics();

    try f.link(generation.CURRENT_SYMLINK, "gen-1");
    const managed: Managed = .{ .dir = dir, .current = 1 };
    try testing.expectError(error.PermissionDenied, activateGeneration(ctx, managed, f.store_root, f.profile_dir, 2, .presence));
    try errors.expectExplained(ctx, error.PermissionDenied, expected);
}

test "a newest manifest that is not valid leaves the earlier failure in place" {
    var f = try Fixture.init();
    defer f.deinit();
    const ctx = &f.env.ctx;
    const io = path.currentIo();
    try f.realization("gen-1", 1);
    var dir = try openProfile(f.profile_dir);
    defer dir.close(io);
    try dir.writeFile(io, .{ .sub_path = "gen-1/" ++ generation.MANIFEST_FILENAME, .data = "not a manifest {" });
    ctx.recordFailure(error.InvalidManifest, "earlier", null);
    try expectRealization(try resolve(ctx, f.store_root, f.profile_dir), .only_generation, 1);
    try errors.expectExplained(ctx, error.InvalidManifest, .{ .subject = "earlier" });
}

test "summarize reports a broken profile with its generations" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.realization("gen-1", 1);
    try f.realization("gen-2", 2);
    const summary = try summarize(&f.env.ctx, f.store_root, f.profile_dir);
    try testing.expectEqual(Active{ .broken = .lost_current }, summary.active);
    try testing.expectEqual(@as(usize, 2), summary.generations);
    try testing.expect(!summary.awaiting_adoption);
}
