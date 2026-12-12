//! Typed command results. A handler that answers a question returns its
//! answer as a `Payload` instead of formatted text, and the CLI renders it
//! once per output format. Tests assert on the payload, not on output.

const std = @import("std");
const mere = @import("mere");
const ui = mere.ui;
const emit = ui.emit;

pub const SearchHit = mere.search.SearchResult;

pub const ProfileSummary = struct {
    name: []const u8,
    /// The system profile keeps numbered generations; a named profile has one
    /// live tree.
    state: State,

    pub const State = union(enum) {
        system: struct { current: ?u32, generations: usize },
        /// A named profile whose tree has been published.
        published,
        /// A named profile with nothing published yet.
        empty,
    };
};

pub const Payload = union(enum) {
    /// `mere search`: matching packages, in the order the search returned.
    search_hits: []SearchHit,
    /// `mere profile list`: every profile, sorted by name. Null when the
    /// profiles directory does not exist.
    profiles: ?[]ProfileSummary,

    /// Free everything the payload owns. Payloads are allocated with the
    /// allocator passed here.
    pub fn deinit(self: *Payload, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .search_hits => |hits| {
                for (hits) |*hit| hit.deinit(allocator);
                allocator.free(hits);
            },
            .profiles => |maybe| if (maybe) |profiles| {
                for (profiles) |profile| allocator.free(profile.name);
                allocator.free(profiles);
            },
        }
        self.* = undefined;
    }
};

/// Write a payload as the human-readable result of a command.
pub fn renderHuman(ctx: *mere.Context, phase: ?ui.Phase, payload: *const Payload) void {
    switch (payload.*) {
        .search_hits => |hits| for (hits) |hit| renderSearchHit(ctx, phase, hit),
        .profiles => |maybe| renderProfiles(ctx, phase, maybe),
    }
}

fn renderSearchHit(ctx: *mere.Context, phase: ?ui.Phase, hit: SearchHit) void {
    var release_buf: [16]u8 = undefined;
    // A u32 has at most 10 digits.
    const release_text = std.mem.print(&release_buf, "{d}", .{hit.release}) catch unreachable;
    const local = [_]ui.Segment{
        .{ .text = hit.repo_name, .kind = .label },
        .{ .text = " ", .kind = .normal },
        .{ .text = "[local]", .kind = .label },
        .{ .text = " / ", .kind = .normal },
        .{ .text = hit.name, .kind = .detail },
        .{ .text = " ", .kind = .normal },
        .{ .text = hit.version, .kind = .detail },
        .{ .text = "-", .kind = .normal },
        .{ .text = release_text, .kind = .detail },
        .{ .text = " (", .kind = .normal },
        .{ .text = hit.arch, .kind = .detail },
        .{ .text = ")", .kind = .normal },
    };
    // A remote hit is the same line without the " [local]" marker.
    const segments: []const ui.Segment = if (hit.is_local) &local else &.{
        local[0], local[3], local[4], local[5], local[6], local[7], local[8], local[9], local[10], local[11],
    };
    emit.resultSegments(ctx, phase, segments);
}

fn renderProfiles(ctx: *mere.Context, phase: ?ui.Phase, maybe: ?[]const ProfileSummary) void {
    const profiles = maybe orelse {
        emit.resultLine(ctx, phase, "No profiles found (profiles directory does not exist)");
        return;
    };
    emit.resultLine(ctx, phase, "Profiles:");
    if (profiles.len == 0) {
        emit.resultLine(ctx, phase, "(no profiles found)");
        return;
    }
    for (profiles) |profile| {
        switch (profile.state) {
            .system => |system| if (system.current) |gen| {
                emit.resultFmt(ctx, phase, "{s} [system]: gen-{d} ({d} generations)", .{ profile.name, gen, system.generations });
            } else {
                emit.resultFmt(ctx, phase, "{s} [system]: (no current generation, {d} generations)", .{ profile.name, system.generations });
            },
            .published => emit.resultFmt(ctx, phase, "{s}: root", .{profile.name}),
            .empty => emit.resultFmt(ctx, phase, "{s}: (empty)", .{profile.name}),
        }
    }
}
