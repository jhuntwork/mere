//! Typed command results. A handler that answers a question returns its
//! answer as a `Payload` instead of formatted text, and the CLI renders it
//! once per output format. Tests assert on the payload, not on output.

const std = @import("std");
const mere = @import("mere");
const ui = mere.ui;
const emit = ui.emit;
const topics_mod = @import("topics.zig");

pub const SearchHit = mere.search.SearchResult;

pub const ProfileSummary = struct {
    /// Owned.
    name: []const u8,
    state: State,

    pub const State = union(enum) {
        system: struct { current: ?u32, generations: usize },
        /// A named profile with something installed.
        published: Named,
        /// A named profile with nothing installed.
        empty,
        /// A named profile with generations but no usable `current`
        /// (§15.3.1). The reason is static text.
        broken: struct { reason: []const u8, generations: usize, awaiting_adoption: bool },
        /// A named profile that could not be read, such as another user's
        /// private one. The reason is owned.
        unreadable: []const u8,

        pub fn deinit(self: State, allocator: std.mem.Allocator) void {
            switch (self) {
                .unreadable => |reason| allocator.free(reason),
                else => {},
            }
        }
    };

    pub const Named = struct {
        /// The active generation; null when the profile is still in the
        /// single-root layout.
        current: ?u32,
        generations: usize,
        /// It holds a change from an older release that is not in effect
        /// until a change or `mere store clean` adopts it.
        awaiting_adoption: bool,
    };
};

pub const Generations = struct {
    /// The profile's name; owned.
    profile: []u8,
    /// Oldest first.
    list: []GenerationSummary,
};

pub const GenerationSummary = struct {
    number: u32,
    /// The profile's active generation: the one `current` points at, or
    /// for a named profile whose `current` is missing, the one read instead.
    current: bool,
    /// Has a GC root, so `mere store clean` keeps what it references.
    rooted: bool,
    /// Marked with `mere store generation keep`.
    kept: bool,
};

/// What `mere store verify` checked and found.
pub const Verification = struct {
    report: mere.verify.VerifyResult,
    /// Which checks ran.
    store: bool,
    profiles: bool,
    gc_roots: bool,
};

/// `mere key fingerprint`: a key file and the fingerprint of its public key.
pub const KeyFingerprint = struct {
    /// As given on the command line.
    path: []const u8,
    /// A secret key's fingerprint is that of the public key derived from it.
    kind: KeyKind,
    fingerprint: []const u8,
};

pub const KeyKind = enum { public, secret };

/// A public key `mere key list` found.
pub const KeySummary = struct {
    path: []const u8,
    scope: Scope,
    fingerprint: []const u8,

    pub const Scope = enum {
        /// In the root's `/mere/keys`.
        system,
        /// In the user's `~/.mere/keys`.
        user,
    };
};

/// What `mere etc diff` compared and found.
pub const EtcDiff = struct {
    /// The active default and the live /etc entry it was compared with.
    /// Allocated with the allocator it holds.
    lookup: mere.etc.ActiveTemplateLookup,
    /// `diff -u` of the live file against the default, when both are regular
    /// files, or the live one is missing, and they differ.
    diff: ?[]const u8,
};

/// What `mere status` found: every service, or one service in detail.
pub const ServiceStatus = union(enum) {
    /// Sorted by name.
    list: []mere.services.ListEntry,
    /// The service named. The payload owns all of it, name included.
    detail: mere.services.StatusDetail,
};

/// What `mere why` found. Everything but the struct itself is allocated in
/// `arena`.
pub const Why = struct {
    arena: std.heap.ArenaAllocator,
    profile: []const u8,
    package: []const u8,
    version: []const u8,
    release: u32,
    requested: bool,
    /// See `WhyView`.
    needed_by: []const []const u8,
    chains: []const []const []const u8,
    matches_installed: bool,

    /// An empty answer about nothing, allocated with `allocator`; fill it in
    /// with `arena`'s allocator.
    pub fn create(allocator: std.mem.Allocator) !*Why {
        const why = try allocator.create(Why);
        why.* = .{
            .arena = .init(allocator),
            .profile = "",
            .package = "",
            .version = "",
            .release = 0,
            .requested = false,
            .needed_by = &.{},
            .chains = &.{},
            .matches_installed = true,
        };
        return why;
    }

    pub fn destroy(self: *Why, allocator: std.mem.Allocator) void {
        self.arena.deinit();
        allocator.destroy(self);
    }
};

/// What `mere explain` explains: one error code, or every code.
pub const Explanation = struct {
    /// In the order `mere.errors.Code` declares them. Allocated, like each
    /// `fix`, with the allocator the payload is freed with.
    entries: []Entry,
    /// Every code was asked for, not one.
    all: bool,

    pub const Entry = struct {
        code: mere.errors.Code,
        /// The code's default fix, naming the root the command was given.
        fix: ?[]const u8,
    };
};

/// What `mere help` shows: one topic, or the list of every topic.
pub const HelpTopics = struct {
    /// Static: the topics are compiled in.
    topics: []const topics_mod.Topic,
    /// Every topic was asked for, not one.
    all: bool,
};

/// What an install, upgrade, uninstall or profile apply changed, or with
/// `--dry-run` would change.
pub const Change = struct {
    /// The plans, one per profile the command changed, in the order they were
    /// computed, with whether system activation was deferred and whether a
    /// plan is missing. Each plan was printed when it was computed, before
    /// any work, so rendering a change for people does not print them again.
    plans: mere.plan.Collector,
    dry_run: bool,
    /// `mere profile apply`: the file applied. Allocated in `plans`.
    applied_from: ?[]const u8 = null,
    /// The profile the command was asked to change. Allocated in `plans`.
    profile: []const u8,

    /// Start collecting the plans a command computes. The context records
    /// into the change until `finish` or `abandon`.
    pub fn begin(ctx: *mere.Context, profile: []const u8, dry_run: bool) !*Change {
        const change = try ctx.allocator.create(Change);
        errdefer ctx.allocator.destroy(change);
        change.* = .{ .plans = .init(ctx.allocator), .dry_run = dry_run, .profile = undefined };
        errdefer change.plans.deinit();
        change.profile = try change.plans.allocator().dupe(u8, profile);
        ctx.plan_collector = &change.plans;
        return change;
    }

    /// Stop collecting and hand the change over as the command's payload.
    pub fn finish(change: *Change, ctx: *mere.Context) Payload {
        ctx.plan_collector = null;
        return .{ .change = change };
    }

    /// Stop collecting and free the change, for a command that failed.
    pub fn abandon(change: *Change, ctx: *mere.Context) void {
        ctx.plan_collector = null;
        destroy(change, ctx.allocator);
    }

    fn destroy(change: *Change, allocator: std.mem.Allocator) void {
        change.plans.deinit();
        allocator.destroy(change);
    }
};

pub const Payload = union(enum) {
    /// `mere search`: matching packages, in the order the search returned.
    search_hits: []SearchHit,
    /// `mere profile list`: every profile, sorted by name. Null when the
    /// profiles directory does not exist.
    profiles: ?[]ProfileSummary,
    /// `mere store generation list`: a profile's generations.
    generations: Generations,
    /// `mere store verify`: the report, whether or not it found issues. A
    /// report with issues is returned with a failure.
    verification: Verification,
    /// `mere etc status`: every /etc default the active system generation
    /// provides, sorted by path, with its state. Allocated with the allocator
    /// the status holds.
    etc_status: mere.etc.TemplateStatus,
    /// `mere etc diff`: one /etc path against its active default.
    etc_diff: EtcDiff,
    /// `mere key fingerprint`.
    key_fingerprint: KeyFingerprint,
    /// `mere key list`: system keys, then the user's, each in directory order.
    keys: []KeySummary,
    /// `mere status`.
    service_status: ServiceStatus,
    /// `mere why`.
    why: *Why,
    /// `mere info`.
    info: *mere.package_info.Info,
    /// `mere history`.
    history: *mere.history.History,
    /// `mere rollback`.
    rollback: *mere.rollback.Plan,
    /// `mere install`, `upgrade`, `uninstall` and `profile apply`.
    change: *Change,
    /// `mere explain`.
    explanation: Explanation,
    /// `mere help` with a topic, or with none under `--json`.
    help_topics: HelpTopics,
    /// `mere doctor`: every check, in the order it ran.
    doctor: *mere.doctor.Report,
    /// `mere describe`: the description of the command surface, which the
    /// CLI writes from the registered command tree.
    surface,

    /// Free everything the payload owns. Payloads are allocated with the
    /// allocator passed here.
    pub fn deinit(self: *Payload, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .search_hits => |hits| {
                for (hits) |*hit| hit.deinit(allocator);
                allocator.free(hits);
            },
            .profiles => |maybe| if (maybe) |profiles| {
                for (profiles) |profile| {
                    allocator.free(profile.name);
                    profile.state.deinit(allocator);
                }
                allocator.free(profiles);
            },
            .generations => |generations| {
                allocator.free(generations.profile);
                allocator.free(generations.list);
            },
            .verification => |*verification| verification.report.deinit(allocator),
            .etc_status => |*status| status.deinit(),
            .etc_diff => |*etc_diff| {
                etc_diff.lookup.deinit();
                if (etc_diff.diff) |text| allocator.free(text);
            },
            .key_fingerprint => |key| {
                allocator.free(key.path);
                allocator.free(key.fingerprint);
            },
            .keys => |keys| {
                for (keys) |key| {
                    allocator.free(key.path);
                    allocator.free(key.fingerprint);
                }
                allocator.free(keys);
            },
            .service_status => |*status| switch (status.*) {
                .list => |entries| {
                    for (entries) |entry| allocator.free(entry.name);
                    allocator.free(entries);
                },
                .detail => |*detail| {
                    allocator.free(detail.name);
                    detail.deinit(allocator);
                },
            },
            .why => |why| why.destroy(allocator),
            .info => |info| info.destroy(allocator),
            .history => |history| history.destroy(allocator),
            .rollback => |plan| plan.destroy(allocator),
            .change => |change| Change.destroy(change, allocator),
            .explanation => |explanation| {
                for (explanation.entries) |entry| if (entry.fix) |fix| allocator.free(fix);
                allocator.free(explanation.entries);
            },
            .help_topics => {},
            .doctor => |report| report.destroy(),
            .surface => {},
        }
        self.* = undefined;
    }
};

/// Which result a command returns, as `CommandMeta.result` names it.
pub const Tag = std.meta.Tag(Payload);

/// Write a payload as the human-readable result of a command. The CLI writes
/// `surface` itself.
pub fn renderHuman(ctx: *mere.Context, phase: ?ui.Phase, payload: *const Payload) void {
    switch (payload.*) {
        .search_hits => |hits| for (hits) |hit| renderSearchHit(ctx, phase, hit),
        .profiles => |maybe| renderProfiles(ctx, phase, maybe),
        .generations => |*generations| renderGenerations(ctx, phase, generations),
        .verification => |*verification| renderVerification(ctx, phase, verification),
        .etc_status => |*status| renderEtcStatus(ctx, phase, status),
        .etc_diff => |*etc_diff| renderEtcDiff(ctx, phase, etc_diff),
        .key_fingerprint => |key| {
            const segments = [_]ui.Segment{
                .{ .text = "fingerprint", .kind = .label },
                .{ .text = ": ", .kind = .normal },
                .{ .text = key.fingerprint, .kind = .detail },
            };
            emit.resultSegments(ctx, phase, &segments);
        },
        .keys => |keys| {
            if (keys.len == 0) emit.resultLine(ctx, phase, "No keys found");
            for (keys) |key| emit.resultFmt(ctx, phase, "{s}: {s}", .{ std.fs.path.basename(key.path), key.fingerprint });
        },
        .service_status => |*status| switch (status.*) {
            .list => |entries| renderServiceList(ctx, phase, entries),
            .detail => |*detail| renderServiceDetail(ctx, phase, detail),
        },
        .why => |why| renderWhy(ctx, phase, why),
        .info => |info| renderInfo(ctx, phase, info),
        .history => |history| renderHistory(ctx, phase, history),
        .rollback => |plan| renderRollback(ctx, phase, plan),
        .change => |change| renderChange(ctx, phase, change),
        .explanation => |*explanation| renderExplanation(ctx, phase, explanation),
        // One topic is written as it is, by `rawHuman`.
        .help_topics => |list| for (list.topics) |topic| {
            emit.resultFmt(ctx, phase, "{s:<10}  {s}", .{ topic.name, topic.summary });
        },
        .doctor => |report| renderDoctor(ctx, phase, report),
        .surface => unreachable,
    }
}

/// A result the CLI writes to stdout exactly as it is, instead of rendering
/// it with `renderHuman`: text a person may page through or a program may
/// read, such as a diff for `patch`.
pub fn rawHuman(payload: *const Payload) ?[]const u8 {
    return switch (payload.*) {
        .etc_diff => |etc_diff| etc_diff.diff,
        .help_topics => |list| if (list.all or list.topics.len != 1) null else list.topics[0].text,
        else => null,
    };
}

// JSON views. Under `--json` each payload is written as its view: a plain
// struct that `std.json` serializes field by field, in declaration order.
// The view types are the schema: `describe` derives each result's fields
// from them. Within `json_schema_version`, fields and enum values are only
// added; removing, renaming or retyping one bumps it.

/// The `schema_version` of every `--json` document.
pub const json_schema_version: u32 = 1;

/// The view of each payload, written as the document's `result`. `surface`
/// has none: its result is the `describe` document.
pub fn View(comptime tag: Tag) type {
    return switch (tag) {
        .search_hits => SearchView,
        .profiles => ProfilesView,
        .generations => GenerationsView,
        .verification => VerificationView,
        .etc_status => EtcStatusView,
        .etc_diff => EtcDiffView,
        .key_fingerprint => KeyFingerprint,
        .keys => KeysView,
        .service_status => ServicesView,
        .why => WhyView,
        .info => InfoView,
        .history => HistoryView,
        .rollback => RollbackView,
        .change => ChangeView,
        .explanation => ExplanationView,
        .help_topics => HelpTopicsView,
        .doctor => DoctorView,
        .surface => void,
    };
}

pub const SearchView = struct {
    hits: []const Hit,

    pub const Hit = struct {
        repository: []const u8,
        /// From a local repository rather than a remote one.
        local: bool,
        name: []const u8,
        version: []const u8,
        release: u32,
        arch: []const u8,
    };
};

pub const ProfilesView = struct {
    /// Sorted by name; empty when the root has no profiles directory.
    profiles: []const Profile,

    pub const Kind = enum { system, named };
    pub const State = enum { published, empty, broken, unreadable };

    pub const Profile = struct {
        name: []const u8,
        kind: Kind,
        /// For a named profile; null for the system profile.
        state: ?State,
        /// The active generation; null when there is none, when the profile
        /// is broken or unreadable, and for a named profile still in the
        /// single-root layout.
        current_generation: ?u32,
        /// How many generations the profile has; null when it is unreadable.
        /// A named profile in the single-root layout has none and is still
        /// published: `state` says whether anything is installed.
        generations: ?usize,
        /// A named profile holds a change from an older release that is not
        /// in effect until a change or `mere store clean` adopts it.
        awaiting_adoption: bool,
        /// Why a broken or unreadable profile could not be read; null
        /// otherwise.
        problem: ?[]const u8,
    };
};

pub const GenerationsView = struct {
    /// The profile the generations belong to.
    profile: []const u8,
    /// Oldest first; empty when the profile has none.
    generations: []const GenerationSummary,
};

pub const DoctorView = struct {
    /// In the order they ran. A root that is not initialized has only the
    /// root check and those about the machine.
    checks: []const mere.doctor.Check,
    problems: usize,
    warnings: usize,
};

pub const HistoryView = struct {
    profile: []const u8,
    /// The profile is still in the single-root layout, so it has no
    /// generations until its next change.
    single_root: bool,
    /// Why no generation is active, for a broken profile; null otherwise.
    problem: ?[]const u8,
    /// Oldest first.
    entries: []const Entry,

    pub const Entry = mere.history.Entry;
};

pub const RollbackView = struct {
    profile: []const u8,
    /// The generation that was active.
    from: u32,
    /// The generation rolled back to; equal to `from` when it already was
    /// active.
    to: u32,
    /// `--dry-run`: nothing was activated.
    dry_run: bool,
    /// How `to`'s packages differ from `from`'s, by package name; null when
    /// `from`'s manifest could not be read.
    changes: ?[]const PackageChange,
    /// For the system profile once activated: what activation did to /etc
    /// and boot artifacts. Null otherwise, including when `to` was already
    /// active.
    system: ?System,

    pub const PackageChange = mere.history.Change;
    pub const System = mere.rollback.Plan.System;
};

pub const VerificationView = struct {
    /// Each check is null when it did not run.
    store: ?Check,
    profiles: ?Check,
    gc_roots: ?Check,
    /// With `--runtime`: advisory findings about each profile's dynamic
    /// executables, which are not issues and do not fail the verification.
    /// Null otherwise.
    runtime: ?Runtime,
    /// Every issue found, in the order found.
    issues: []const Issue,

    pub const Runtime = struct {
        /// Dynamic executables inspected, counted once per generation.
        checked: usize,
        diagnostics: []const Diagnostic,

        pub const Diagnostic = mere.runtime_verify.Diagnostic;
    };

    pub const Check = struct {
        /// Store objects, profile realizations or GC roots checked.
        checked: usize,
        issues: usize,
    };

    pub const Issue = struct {
        kind: mere.verify.IssueKind,
        path: []const u8,
        message: []const u8,
    };
};

pub const EtcStatusView = struct {
    /// Counts over every /etc path the active system generation provides a
    /// default for.
    differing: usize,
    missing: usize,
    unchanged: usize,
    /// The paths that differ from their default or are missing, sorted by
    /// path. Unchanged paths are only counted.
    drift: []const Drift,

    pub const State = enum { differing, missing };

    pub const Drift = struct {
        /// The live path, under the root.
        path: []const u8,
        state: State,
        /// The package that provides the default.
        package: []const u8,
    };
};

pub const EtcDiffView = struct {
    /// The live path, under the root.
    path: []const u8,
    /// The package that provides the default.
    package: []const u8,
    state: State,
    /// What is at `path` now; null when nothing is.
    live: ?Node,
    /// The active default, in the store. A script that wants the content
    /// compares the two paths itself; without `--json` the command prints
    /// the diff.
    default: Node,

    pub const State = enum { unchanged, differing, missing };

    pub const Node = struct {
        path: []const u8,
        kind: Kind,
        /// A symlink's target; null for anything else.
        target: ?[]const u8,

        pub const Kind = enum { file, symlink, directory, other };
    };
};

pub const KeysView = struct {
    /// System keys, then the user's. Whether a repository trusts a key is
    /// its own configuration's business, not the key's.
    keys: []const KeySummary,
};

pub const ServicesView = struct {
    /// `mere status`: every service, sorted by name, without `detail`.
    /// `mere status <name>`: that service alone, with it.
    services: []const Service,

    pub const Service = struct {
        name: []const u8,
        /// The state in the init system's own words, which differ between
        /// providers: s6-rc's list says up, failing or -, dinit's says
        /// started, stopped or failed, and a detail gives dinit's full state.
        state: []const u8,
        /// Whether the service starts at boot.
        boot: mere.services.BootState,
        detail: ?Detail,
    };

    pub const Detail = struct {
        kind: mere.services.ServiceKind,
        /// The services it depends on directly. They are read from s6-rc
        /// only, so under dinit this is empty.
        dependencies: []const []const u8,
        /// The s6-rc pipeline a daemon belongs to, if any.
        pipeline: ?[]const u8,
        /// Where a daemon logs: a directory under s6-rc, a file under dinit.
        logs: ?[]const u8,
    };
};

pub const WhyView = struct {
    profile: []const u8,
    package: []const u8,
    /// The installed version.
    version: []const u8,
    release: u32,
    /// The package was asked for, rather than installed for another.
    requested: bool,
    /// The installed packages that depend on it directly, sorted by name.
    needed_by: []const []const u8,
    /// One per requested package that needs it, sorted by that package's
    /// name: the shortest chain from this package to it, each name
    /// depending directly on the one before. Empty when nothing requested
    /// needs it.
    chains: []const []const []const u8,
    /// Dependencies come from resolving the profile again with the
    /// installed versions held. False when a repository no longer offers
    /// an installed version, so the answer describes the version it offers
    /// instead.
    matches_installed: bool,
};

pub const InfoView = struct {
    package: []const u8,
    /// The build the resolver would choose: the newest version across the
    /// repositories that could be read, then the higher-priority
    /// repository's, then this architecture's over "any". Null when none
    /// offers it.
    offered: ?Offered,
    /// The package as installed in the profile looked in; null when it is
    /// not installed there.
    installed: ?Installed,
    /// Repositories whose metadata could not be read and were skipped; when
    /// `offered` is null the package may be in one of them.
    skipped_repositories: usize,

    pub const Offered = struct {
        repository: []const u8,
        version: []const u8,
        release: u32,
        arch: []const u8,
        /// Recorded by the build from the package's recipe; null, or empty,
        /// for builds that recorded none.
        description: ?[]const u8,
        url: ?[]const u8,
        licenses: []const []const u8,
        source_urls: []const []const u8,
        /// What the build needs, sorted by resource.
        needs: []const Resource,
        /// What the build provides, sorted by resource.
        provides: []const Resource,
    };

    /// `resource` is a soname, an interpreter path, a command or a
    /// package; `kind` says which: "elf-needed", "elf-interpreter",
    /// "script-interpreter", "split-runtime", "elf-soname" or "bin".
    pub const Resource = mere.package_info.Resource;

    pub const Installed = struct {
        profile: []const u8,
        version: []const u8,
        release: u32,
        /// The package was asked for, rather than installed for another.
        requested: bool,
        /// Total bytes of the files in its store object; null when the
        /// store object could not be read.
        size: ?u64,
    };
};

pub const ChangeView = struct {
    /// The profile the command was asked to change.
    profile: []const u8,
    dry_run: bool,
    /// The system profile's change was, or would be, made in the store only;
    /// a privileged run activates it.
    activation_deferred: bool,
    /// A plan was computed but could not be recorded, so `plans` is missing
    /// a change the command made.
    incomplete: bool,
    /// `mere profile apply`: the file applied.
    applied_from: ?[]const u8,
    /// One per profile changed, in the order they were computed.
    plans: []const Plan,

    pub const Plan = struct {
        profile: []const u8,
        /// Packages the change leaves as they are.
        unchanged: usize,
        entries: []const Entry,
    };

    pub const Entry = struct {
        name: []const u8,
        change: mere.plan.Change,
        /// Null for an added package.
        old: ?Artifact,
        /// Null for a removed package.
        new: ?Artifact,
        /// Asked for by the user, as opposed to needed by another package.
        requested: bool,
        /// The packages after the change that depend on this one directly.
        needed_by: []const []const u8,
    };

    pub const Artifact = struct {
        version: []const u8,
        release: u32,
        content_hash: []const u8,

        fn of(artifact: ?mere.plan.Artifact) ?Artifact {
            const source = artifact orelse return null;
            return .{ .version = source.version, .release = source.release, .content_hash = source.content_hash };
        }
    };
};

pub const ExplanationView = struct {
    /// One code, or every code in a stable order.
    codes: []const Code,

    pub const Code = struct {
        code: mere.errors.Code,
        class: mere.errors.ExitClass,
        exit_status: u8,
        /// One line.
        meaning: []const u8,
        /// What usually causes it and what to do.
        detail: []const u8,
        /// The command to run next, when the code alone says what it is.
        fix: ?[]const u8,
    };
};

pub const HelpTopicsView = struct {
    /// One topic, or every topic in the order `mere help` lists them.
    topics: []const Topic,

    pub const Topic = struct {
        name: []const u8,
        /// One line.
        summary: []const u8,
        /// The guide, as `mere help <topic>` writes it: plain text with
        /// line breaks.
        text: []const u8,
    };
};

/// A failure under `--json`, written as the document's `error`.
pub const ErrorView = struct {
    code: mere.errors.Code,
    class: mere.errors.ExitClass,
    /// What failed, without the subject and detail.
    message: []const u8,
    /// The thing that failed: a path, package, profile or URL.
    subject: ?[]const u8,
    detail: ?[]const u8,
    /// What each layer above the failure was doing, innermost first.
    frames: []const []const u8,
    /// The command to run next.
    hint: ?[]const u8,
};

/// Write `payload` as its view. Views borrow the payload's strings; the
/// arrays they need are allocated in `arena`.
pub fn writeJson(arena: std.mem.Allocator, payload: *const Payload, jw: *std.json.Stringify) !void {
    switch (payload.*) {
        .search_hits => |hits| {
            const views = try arena.alloc(SearchView.Hit, hits.len);
            for (hits, views) |hit, *view| view.* = .{
                .repository = hit.repo_name,
                .local = hit.is_local,
                .name = hit.name,
                .version = hit.version,
                .release = hit.release,
                .arch = hit.arch,
            };
            try jw.write(SearchView{ .hits = views });
        },
        .profiles => |maybe| {
            const profiles = maybe orelse &.{};
            const views = try arena.alloc(ProfilesView.Profile, profiles.len);
            for (profiles, views) |profile, *view| view.* = switch (profile.state) {
                .system => |system| .{
                    .name = profile.name,
                    .kind = .system,
                    .state = null,
                    .current_generation = system.current,
                    .generations = system.generations,
                    .awaiting_adoption = false,
                    .problem = null,
                },
                .published => |named| .{
                    .name = profile.name,
                    .kind = .named,
                    .state = .published,
                    .current_generation = named.current,
                    .generations = named.generations,
                    .awaiting_adoption = named.awaiting_adoption,
                    .problem = null,
                },
                .empty => .{
                    .name = profile.name,
                    .kind = .named,
                    .state = .empty,
                    .current_generation = null,
                    .generations = 0,
                    .awaiting_adoption = false,
                    .problem = null,
                },
                .broken => |broken| .{
                    .name = profile.name,
                    .kind = .named,
                    .state = .broken,
                    .current_generation = null,
                    .generations = broken.generations,
                    .awaiting_adoption = broken.awaiting_adoption,
                    .problem = broken.reason,
                },
                .unreadable => |reason| .{
                    .name = profile.name,
                    .kind = .named,
                    .state = .unreadable,
                    .current_generation = null,
                    .generations = null,
                    .awaiting_adoption = false,
                    .problem = reason,
                },
            };
            try jw.write(ProfilesView{ .profiles = views });
        },
        .generations => |generations| try jw.write(GenerationsView{ .profile = generations.profile, .generations = generations.list }),
        .verification => |*verification| {
            const report = &verification.report;
            const issues = try arena.alloc(VerificationView.Issue, report.issues.items.len);
            for (report.issues.items, issues) |issue, *view| view.* = .{ .kind = issue.kind, .path = issue.path, .message = issue.message };
            try jw.write(VerificationView{
                .runtime = if (report.runtime) |r| .{ .checked = r.checked, .diagnostics = r.diagnostics.items } else null,
                .store = if (verification.store) .{ .checked = report.store_checked, .issues = report.store_issues } else null,
                .profiles = if (verification.profiles) .{ .checked = report.profile_realizations_checked, .issues = report.profile_issues } else null,
                .gc_roots = if (verification.gc_roots) .{ .checked = report.gc_roots_checked, .issues = report.gc_roots_issues } else null,
                .issues = issues,
            });
        },
        .etc_status => |*status| {
            const drift = try arena.alloc(EtcStatusView.Drift, status.missing + status.differing);
            var count: usize = 0;
            for (status.entries.items) |entry| {
                const state: EtcStatusView.State = switch (entry.state) {
                    .identical => continue,
                    .missing => .missing,
                    .different => .differing,
                };
                drift[count] = .{ .path = entry.etc_path, .state = state, .package = entry.package_name };
                count += 1;
            }
            try jw.write(EtcStatusView{
                .differing = status.differing,
                .missing = status.missing,
                .unchanged = status.identical,
                .drift = drift[0..count],
            });
        },
        .key_fingerprint => |key| try jw.write(key),
        .keys => |keys| try jw.write(KeysView{ .keys = keys }),
        .service_status => |*status| switch (status.*) {
            .list => |entries| {
                const views = try arena.alloc(ServicesView.Service, entries.len);
                for (entries, views) |entry, *view| view.* = .{
                    .name = entry.name,
                    .state = entry.state,
                    .boot = entry.boot_state,
                    .detail = null,
                };
                try jw.write(ServicesView{ .services = views });
            },
            .detail => |*detail| try jw.write(ServicesView{ .services = &.{.{
                .name = detail.name,
                .state = detail.state,
                .boot = detail.boot_state,
                .detail = .{
                    .kind = detail.kind,
                    .dependencies = detail.dependencies.items,
                    .pipeline = detail.pipeline,
                    .logs = detail.log_dir,
                },
            }} }),
        },
        .info => |info| try writeInfo(jw, info),
        .history => |history| try jw.write(HistoryView{
            .profile = history.profile,
            .single_root = history.single_root,
            .problem = history.problem,
            .entries = history.entries,
        }),
        .rollback => |plan| try jw.write(RollbackView{
            .profile = plan.profile,
            .from = plan.from,
            .to = plan.to,
            .dry_run = plan.dry_run,
            .changes = plan.changes,
            .system = plan.system,
        }),
        .why => |why| try jw.write(WhyView{
            .profile = why.profile,
            .package = why.package,
            .version = why.version,
            .release = why.release,
            .requested = why.requested,
            .needed_by = why.needed_by,
            .chains = why.chains,
            .matches_installed = why.matches_installed,
        }),
        .etc_diff => |*etc_diff| {
            const entry = etc_diff.lookup.entry();
            try jw.write(EtcDiffView{
                .path = entry.etc_path,
                .package = entry.package_name,
                .state = switch (entry.state) {
                    .identical => .unchanged,
                    .different => .differing,
                    .missing => .missing,
                },
                .live = if (entry.live_kind) |kind| .{
                    .path = entry.etc_path,
                    .kind = switch (kind) {
                        .file => .file,
                        .sym_link => .symlink,
                        .directory => .directory,
                        else => .other,
                    },
                    .target = entry.live_link,
                } else null,
                .default = .{
                    .path = entry.source_path,
                    .kind = if (entry.source_link != null) .symlink else .file,
                    .target = entry.source_link,
                },
            });
        },
        .doctor => |report| try jw.write(DoctorView{
            .checks = report.checks,
            .problems = report.count(.problem),
            .warnings = report.count(.warning),
        }),
        .explanation => |explanation| {
            const codes = try arena.alloc(ExplanationView.Code, explanation.entries.len);
            for (explanation.entries, codes) |entry, *view| view.* = .{
                .code = entry.code,
                .class = entry.code.class(),
                .exit_status = entry.code.class().exitCode(),
                .meaning = entry.code.meaning(),
                .detail = entry.code.detail(),
                .fix = entry.fix,
            };
            try jw.write(ExplanationView{ .codes = codes });
        },
        .help_topics => |list| {
            const views = try arena.alloc(HelpTopicsView.Topic, list.topics.len);
            for (list.topics, views) |topic, *view| view.* = .{ .name = topic.name, .summary = topic.summary, .text = topic.text };
            try jw.write(HelpTopicsView{ .topics = views });
        },
        .change => |change| {
            const recorded = change.plans.plans.items;
            const plans = try arena.alloc(ChangeView.Plan, recorded.len);
            for (recorded, plans) |source, *plan| {
                const entries = try arena.alloc(ChangeView.Entry, source.entries.len);
                for (source.entries, entries) |entry, *view| view.* = .{
                    .name = entry.name,
                    .change = entry.change,
                    .old = ChangeView.Artifact.of(entry.old),
                    .new = ChangeView.Artifact.of(entry.new),
                    .requested = entry.requested,
                    .needed_by = entry.needed_by,
                };
                plan.* = .{ .profile = source.profile, .unchanged = source.unchanged, .entries = entries };
            }
            try jw.write(ChangeView{
                .profile = change.profile,
                .dry_run = change.dry_run,
                .activation_deferred = change.plans.activation_deferred,
                .incomplete = change.plans.incomplete,
                .applied_from = change.applied_from,
                .plans = plans,
            });
        },
        .surface => unreachable,
    }
}

fn renderGenerations(ctx: *mere.Context, phase: ?ui.Phase, generations: *const Generations) void {
    if (generations.list.len == 0) {
        emit.resultLine(ctx, phase, "No generations found");
        return;
    }
    emit.resultFmt(ctx, phase, "Generations for profile '{s}':", .{generations.profile});
    for (generations.list) |generation| {
        var flags_buf: [3]u8 = undefined;
        var flags_len: usize = 0;
        for ([_]struct { bool, u8 }{
            .{ generation.current, '*' },
            .{ generation.rooted, 'R' },
            .{ generation.kept, 'K' },
        }) |flag| if (flag[0]) {
            flags_buf[flags_len] = flag[1];
            flags_len += 1;
        };
        if (flags_len > 0) {
            emit.resultFmt(ctx, phase, "  gen-{d} [{s}]", .{ generation.number, flags_buf[0..flags_len] });
        } else {
            emit.resultFmt(ctx, phase, "  gen-{d}", .{generation.number});
        }
    }
    emit.resultLine(ctx, phase, "Legend: * = current, R = rooted (GC protected), K = explicitly kept");
}

/// How many changes a history line names before it counts the rest.
const history_changes_shown = 6;

fn renderHistory(ctx: *mere.Context, phase: ?ui.Phase, history: *const mere.history.History) void {
    if (history.entries.len == 0 and history.single_root) {
        emit.resultFmt(ctx, phase, "Profile '{s}' has no history yet: it is in the single-root layout, and its next change starts one", .{history.profile});
        return;
    }
    if (history.entries.len == 0) {
        emit.resultFmt(ctx, phase, "Profile '{s}' has no generations", .{history.profile});
    } else {
        emit.resultFmt(ctx, phase, "History of profile '{s}':", .{history.profile});
    }
    if (history.problem) |problem| emit.resultFmt(ctx, phase, "  no generation is active: {s}", .{problem});
    if (history.single_root) emit.resultLine(ctx, phase, "  no generation is active: the profile is in the single-root layout, and its next change converts it");
    var line: std.Io.Writer.Allocating = .init(ctx.allocator);
    defer line.deinit();
    var previous: ?u32 = null;
    for (history.entries) |entry| {
        line.clearRetainingCapacity();
        writeHistoryEntry(&line.writer, entry, previous) catch {
            emit.logFmtSeverity(ctx, phase, .warn, "cannot format a result line (OutOfMemory)", .{});
            return;
        };
        emit.resultLine(ctx, phase, line.written());
        previous = entry.number;
    }
}

/// One generation: `gen-N (current)  2026-12-16 13:04 UTC  +jq 1.7-1, ...`.
fn writeHistoryEntry(w: *std.Io.Writer, entry: mere.history.Entry, previous: ?u32) std.Io.Writer.Error!void {
    try w.print("  gen-{d}", .{entry.number});
    if (entry.current) try w.writeAll(" (current)");
    if (entry.problem) |problem| return w.print("  {s}", .{problem});
    if (entry.created_at) |seconds| {
        try w.writeAll("  ");
        try writeUtc(w, seconds);
    }
    try w.writeAll("  ");
    const base = entry.base orelse {
        const count = entry.packages orelse 0;
        return w.print("{d} package{s}", .{ count, if (count == 1) "" else "s" });
    };
    if (entry.changes.len == 0) {
        try w.writeAll("no package changes");
    } else for (entry.changes[0..@min(entry.changes.len, history_changes_shown)], 0..) |change, i| {
        if (i > 0) try w.writeAll(", ");
        try writeHistoryChange(w, change);
    }
    if (entry.changes.len > history_changes_shown) try w.print(", and {d} more", .{entry.changes.len - history_changes_shown});
    // Compared with a generation other than the one listed before it: the
    // one it was made from after a rollback, or an older one when the
    // generation before it cannot be read.
    if (previous != base) try w.print(" (from gen-{d})", .{base});
}

/// One line per check, `status  check subject: summary`, a fix under it
/// where there is one, and a count at the end.
fn renderDoctor(ctx: *mere.Context, phase: ?ui.Phase, report: *const mere.doctor.Report) void {
    for (report.checks) |check| {
        if (check.subject) |subject| {
            emit.resultFmt(ctx, phase, "{s:<8} {s} {s}: {s}", .{ @tagName(check.status), @tagName(check.kind), subject, check.summary });
        } else {
            emit.resultFmt(ctx, phase, "{s:<8} {s}: {s}", .{ @tagName(check.status), @tagName(check.kind), check.summary });
        }
        if (check.fix) |fix| emit.resultFmt(ctx, phase, "         fix: {s}", .{fix});
    }
    const problems = report.count(.problem);
    const warnings = report.count(.warning);
    if (problems == 0 and warnings == 0) {
        emit.resultLine(ctx, phase, "No problems found");
    } else {
        emit.resultFmt(ctx, phase, "{d} {s}, {d} {s}", .{
            problems,
            if (problems == 1) "problem" else "problems",
            warnings,
            if (warnings == 1) "warning" else "warnings",
        });
    }
}

/// Every code, one per line with its exit status and meaning; or one code
/// in full.
fn renderExplanation(ctx: *mere.Context, phase: ?ui.Phase, explanation: *const Explanation) void {
    if (explanation.all) {
        for (explanation.entries) |entry| {
            emit.resultFmt(ctx, phase, "{s:<24}{d:>3}  {s}", .{ @tagName(entry.code), entry.code.class().exitCode(), entry.code.meaning() });
        }
        return;
    }
    for (explanation.entries) |entry| {
        const class = entry.code.class();
        emit.resultFmt(ctx, phase, "{s}: {s}", .{ @tagName(entry.code), entry.code.meaning() });
        emit.resultFmt(ctx, phase, "  exit status {d} ({s}): {s}", .{ class.exitCode(), @tagName(class), class.meaning() });
        emit.resultFmt(ctx, phase, "  {s}", .{entry.code.detail()});
        if (entry.fix) |fix| emit.resultFmt(ctx, phase, "  fix: {s}", .{fix});
    }
}

/// `Rolled back profile 'system' from gen-5 to gen-3:`, then one change per
/// line, in history's notation: every change, since this is what the
/// rollback did (or, with `--dry-run`, would do).
fn renderRollback(ctx: *mere.Context, phase: ?ui.Phase, plan: *const mere.rollback.Plan) void {
    if (plan.from == plan.to) {
        emit.resultFmt(ctx, phase, "Profile '{s}' is already at gen-{d}", .{ plan.profile, plan.to });
        return;
    }
    const verb = if (plan.dry_run) "Would roll back" else "Rolled back";
    const changes = plan.changes orelse {
        emit.resultFmt(ctx, phase, "{s} profile '{s}' from gen-{d} to gen-{d} (gen-{d}'s manifest could not be read, so its changes are unknown)", .{ verb, plan.profile, plan.from, plan.to, plan.from });
        renderRollbackSystem(ctx, phase, plan);
        return;
    };
    if (changes.len == 0) {
        emit.resultFmt(ctx, phase, "{s} profile '{s}' from gen-{d} to gen-{d}: no package changes", .{ verb, plan.profile, plan.from, plan.to });
    } else {
        emit.resultFmt(ctx, phase, "{s} profile '{s}' from gen-{d} to gen-{d}:", .{ verb, plan.profile, plan.from, plan.to });
    }
    var line: std.Io.Writer.Allocating = .init(ctx.allocator);
    defer line.deinit();
    for (changes) |change| {
        line.clearRetainingCapacity();
        line.writer.writeAll("  ") catch return emitFormatFailure(ctx, phase);
        writeHistoryChange(&line.writer, change) catch return emitFormatFailure(ctx, phase);
        emit.resultLine(ctx, phase, line.written());
    }
    renderRollbackSystem(ctx, phase, plan);
}

fn renderRollbackSystem(ctx: *mere.Context, phase: ?ui.Phase, plan: *const mere.rollback.Plan) void {
    const system = plan.system orelse return;
    emit.resultFmt(ctx, phase, "/etc: {d} files copied, {d} unchanged, {d} differing; {d} boot artifacts staged; run 'mere etc status'", .{
        system.etc_copied,
        system.etc_unchanged,
        system.etc_differing,
        system.boot_artifacts_staged,
    });
}

fn emitFormatFailure(ctx: *mere.Context, phase: ?ui.Phase) void {
    emit.logFmtSeverity(ctx, phase, .warn, "cannot format a result line (OutOfMemory)", .{});
}

fn writeHistoryChange(w: *std.Io.Writer, change: mere.history.Change) std.Io.Writer.Error!void {
    switch (change.kind) {
        .added => try w.print("+{s} {s}-{d}", .{ change.package, change.to.?.version, change.to.?.release }),
        .removed => try w.print("-{s} {s}-{d}", .{ change.package, change.from.?.version, change.from.?.release }),
        .changed => try w.print("~{s} {s}-{d} -> {s}-{d}", .{ change.package, change.from.?.version, change.from.?.release, change.to.?.version, change.to.?.release }),
        .rebuilt => try w.print("~{s} {s}-{d} (rebuilt)", .{ change.package, change.to.?.version, change.to.?.release }),
    }
}

/// The last second of 9999, the last a four-digit year can show.
const latest_utc_seconds: u64 = 253402300799;

/// `YYYY-MM-DD HH:MM UTC`, or the raw seconds for a time past year 9999,
/// which only a damaged manifest records.
fn writeUtc(w: *std.Io.Writer, seconds: u64) std.Io.Writer.Error!void {
    if (seconds > latest_utc_seconds) return w.print("{d} seconds after 1970", .{seconds});
    const epoch = std.time.epoch;
    const at: epoch.EpochSeconds = .{ .secs = seconds };
    const year_day = at.getEpochDay().calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    const day_seconds = at.getDaySeconds();
    try w.print("{d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2} UTC", .{
        year_day.year,
        month_day.month.numeric(),
        month_day.day_index + 1,
        day_seconds.getHoursIntoDay(),
        day_seconds.getMinutesIntoHour(),
    });
}

fn renderVerification(ctx: *mere.Context, phase: ?ui.Phase, verification: *const Verification) void {
    const report = &verification.report;
    emit.resultLine(ctx, phase, "verify summary:");
    if (verification.store) renderVerifyCheck(ctx, phase, "store", report.store_checked, "", report.store_issues);
    if (verification.profiles) renderVerifyCheck(ctx, phase, "profiles", report.profile_realizations_checked, " realizations", report.profile_issues);
    if (verification.gc_roots) renderVerifyCheck(ctx, phase, "gc-roots", report.gc_roots_checked, "", report.gc_roots_issues);

    if (report.runtime) |runtime| emit.resultFmt(ctx, phase, "  runtime: checked {d} dynamic executables, findings {d} (advisory)", .{ runtime.checked, runtime.diagnostics.items.len });
    defer if (report.runtime) |runtime| renderRuntimeFindings(ctx, phase, runtime.diagnostics.items);

    if (report.issues.items.len == 0) {
        emit.resultLine(ctx, phase, "no issues found.");
        return;
    }
    emit.resultLine(ctx, phase, "issues:");
    for (report.issues.items) |issue| {
        const segments = [_]ui.Segment{
            .{ .text = "  [", .kind = .normal },
            .{ .text = issueKindLabel(issue.kind), .kind = .label },
            .{ .text = "] ", .kind = .normal },
            .{ .text = issue.path, .kind = .detail },
            .{ .text = ": ", .kind = .normal },
            .{ .text = issue.message, .kind = .normal },
        };
        emit.resultSegments(ctx, phase, &segments);
    }
}

/// One line per finding, after the issues: they are not issues, and do not
/// change the exit status.
fn renderRuntimeFindings(ctx: *mere.Context, phase: ?ui.Phase, findings: []const mere.runtime_verify.Diagnostic) void {
    if (findings.len == 0) return;
    emit.resultLine(ctx, phase, "runtime findings (advisory):");
    for (findings) |finding| switch (finding.kind) {
        .missing_symbol => emit.resultFmt(ctx, phase, "  {s}: {s} needs {s}, which nothing it loads at startup exports", .{ finding.entry, finding.object.?, finding.symbol.? }),
        .version_not_found => emit.resultFmt(ctx, phase, "  {s}: {s} needs {s} at version {s}, which is exported only at other versions", .{ finding.entry, finding.object.?, finding.symbol.?, finding.version.? }),
        .incomplete => if (finding.library) |library|
            emit.resultFmt(ctx, phase, "  {s}: not checked: {s} needs {s}, which no search path holds", .{ finding.entry, finding.object.?, library })
        else
            emit.resultFmt(ctx, phase, "  {s}: not checked ({s})", .{ finding.entry, finding.reason orelse "unknown" }),
    };
}

fn renderVerifyCheck(ctx: *mere.Context, phase: ?ui.Phase, subject: []const u8, checked: usize, checked_unit: []const u8, issues: usize) void {
    var checked_buf: ui.DecimalBuffer = undefined;
    var issues_buf: ui.DecimalBuffer = undefined;
    // A usize has at most 20 digits.
    const checked_text = ui.decimal(&checked_buf, checked);
    const issues_text = ui.decimal(&issues_buf, issues);
    const segments = [_]ui.Segment{
        .{ .text = "  ", .kind = .normal },
        .{ .text = subject, .kind = .label },
        .{ .text = ": checked ", .kind = .normal },
        .{ .text = checked_text, .kind = .detail },
        .{ .text = checked_unit, .kind = .normal },
        .{ .text = ", issues ", .kind = .normal },
        .{ .text = issues_text, .kind = if (issues > 0) .warn else .detail },
    };
    emit.resultSegments(ctx, phase, &segments);
}

fn renderEtcStatus(ctx: *mere.Context, phase: ?ui.Phase, status: *const mere.etc.TemplateStatus) void {
    if (status.missing == 0 and status.differing == 0) {
        emit.resultLine(ctx, phase, "No /etc drift relative to the active system generation");
        return;
    }
    emit.resultFmt(ctx, phase, "Active system /etc status: {d} differing, {d} missing, {d} unchanged", .{
        status.differing, status.missing, status.identical,
    });
    for (status.entries.items) |entry| {
        const state_text = switch (entry.state) {
            .identical => continue,
            .missing => "missing",
            .different => "differing",
        };
        emit.resultFmt(ctx, phase, "  {s}: {s} <- {s}", .{ state_text, entry.etc_path, entry.package_name });
    }
    emit.resultLine(ctx, phase, "Use 'mere etc diff <path>' to inspect the active default");
    emit.resultLine(ctx, phase, "Use 'mere etc apply <path>' to install or replace with the active default");
}

/// The diff itself is written raw (see `rawHuman`); this covers the rest.
fn renderEtcDiff(ctx: *mere.Context, phase: ?ui.Phase, etc_diff: *const EtcDiff) void {
    const entry = etc_diff.lookup.entry();
    if (entry.source_link == null and (entry.live_kind == null or entry.live_kind.? == .file)) {
        if (etc_diff.diff == null) emit.resultLine(ctx, phase, "Files are identical");
        return;
    }
    if (entry.state == .identical) {
        emit.resultLine(ctx, phase, "Symlinks are identical");
        return;
    }
    const live = entry.live_link orelse if (entry.live_kind) |kind| @tagName(kind) else "missing";
    emit.resultFmt(ctx, phase, "Current /etc entry: {s}{s}", .{ if (entry.live_link != null) "symlink -> " else "", live });
    if (entry.source_link) |target| {
        emit.resultFmt(ctx, phase, "Active default: symlink -> {s}", .{target});
    } else {
        emit.resultLine(ctx, phase, "Active default: regular file");
    }
}

fn writeInfo(jw: *std.json.Stringify, info: *const mere.package_info.Info) std.Io.Writer.Error!void {
    // Both sides are plain structs of the same shape; the view is spelled
    // out so the schema does not move when the lookup's types do.
    var view: InfoView = .{
        .package = info.name,
        .offered = null,
        .installed = null,
        .skipped_repositories = info.skipped_repositories,
    };
    if (info.offered) |offered| view.offered = .{
        .repository = offered.repository,
        .version = offered.version,
        .release = offered.release,
        .arch = offered.arch,
        .description = offered.description,
        .url = offered.url,
        .licenses = offered.licenses,
        .source_urls = offered.source_urls,
        .needs = offered.needs,
        .provides = offered.provides,
    };
    if (info.installed) |installed| view.installed = .{
        .profile = installed.profile,
        .version = installed.version,
        .release = installed.release,
        .requested = installed.requested,
        .size = installed.size,
    };
    try jw.write(view);
}

fn renderInfo(ctx: *mere.Context, phase: ?ui.Phase, info: *const mere.package_info.Info) void {
    var line: std.Io.Writer.Allocating = .init(ctx.allocator);
    defer line.deinit();
    writeInfoLines(ctx, phase, &line, info) catch {
        emit.logFmtSeverity(ctx, phase, .warn, "cannot format a result line (OutOfMemory)", .{});
    };
}

fn writeInfoLines(ctx: *mere.Context, phase: ?ui.Phase, line: *std.Io.Writer.Allocating, info: *const mere.package_info.Info) std.Io.Writer.Error!void {
    if (info.offered) |offered| {
        emit.resultFmt(ctx, phase, "{s} {s}-{d} ({s}) from repository {s}", .{ info.name, offered.version, offered.release, offered.arch, offered.repository });
        if (offered.description) |text| if (text.len > 0) emit.resultFmt(ctx, phase, "  {s}", .{text});
        if (offered.url) |url| if (url.len > 0) emit.resultFmt(ctx, phase, "  homepage:  {s}", .{url});
        if (offered.licenses.len > 0) {
            line.clearRetainingCapacity();
            try line.writer.writeAll("  licenses:  ");
            try writeJoined(&line.writer, offered.licenses);
            emit.resultLine(ctx, phase, line.written());
        }
    } else {
        const installed = info.installed.?;
        const which = if (info.skipped_repositories > 0) "no repository that could be read" else "no repository";
        emit.resultFmt(ctx, phase, "{s} {s}-{d}: {s} offers it", .{ info.name, installed.version, installed.release, which });
    }

    line.clearRetainingCapacity();
    try line.writer.writeAll("  installed: ");
    if (info.installed) |installed| {
        const same = if (info.offered) |offered|
            std.mem.eql(u8, offered.version, installed.version) and offered.release == installed.release
        else
            true;
        if (same) try line.writer.writeAll("yes") else try line.writer.print("{s}-{d}", .{ installed.version, installed.release });
        try line.writer.print(", {s}, in profile '{s}'", .{ if (installed.requested) "requested" else "a dependency", installed.profile });
        if (installed.size) |size| {
            var buf: [32]u8 = undefined;
            try line.writer.print(" ({s})", .{ui.render_progress.formatBytes(&buf, size)});
        }
    } else {
        try line.writer.writeAll("no");
    }
    emit.resultLine(ctx, phase, line.written());

    if (info.offered) |offered| {
        for ([_]struct { []const u8, []const mere.package_info.Resource }{
            .{ "needs:    ", offered.needs },
            .{ "provides: ", offered.provides },
        }) |row| {
            if (row[1].len == 0) continue;
            line.clearRetainingCapacity();
            try line.writer.print("  {s} ", .{row[0]});
            for (row[1], 0..) |resource, i| {
                if (i > 0) try line.writer.writeAll(", ");
                try line.writer.writeAll(resource.resource);
            }
            emit.resultLine(ctx, phase, line.written());
        }
    }
}

fn writeJoined(writer: *std.Io.Writer, items: []const []const u8) std.Io.Writer.Error!void {
    for (items, 0..) |item, i| {
        if (i > 0) try writer.writeAll(", ");
        try writer.writeAll(item);
    }
}

fn renderWhy(ctx: *mere.Context, phase: ?ui.Phase, why: *const Why) void {
    const kind = if (why.requested) "requested" else "a dependency";
    const note = if (why.requested) "" else " (not requested)";
    emit.resultFmt(ctx, phase, "{s} {s}-{d} is {s} in profile '{s}'{s}", .{ why.package, why.version, why.release, kind, why.profile, note });
    if (why.chains.len == 0 and !why.requested) {
        emit.resultLine(ctx, phase, "  no requested package needs it");
    }
    var line: std.Io.Writer.Allocating = .init(ctx.allocator);
    defer line.deinit();
    for (why.chains) |chain| {
        line.clearRetainingCapacity();
        writeChain(&line.writer, chain) catch {
            emit.logFmtSeverity(ctx, phase, .warn, "cannot format a result line (OutOfMemory)", .{});
            return;
        };
        emit.resultLine(ctx, phase, line.written());
    }
}

/// "  needed by curl, needed by git (requested)" for zlib -> curl -> git.
fn writeChain(writer: *std.Io.Writer, chain: []const []const u8) std.Io.Writer.Error!void {
    try writer.writeAll(" ");
    for (chain[1..], 1..) |name, i| {
        try writer.print("{s} needed by {s}", .{ if (i == 1) "" else ",", name });
    }
    try writer.writeAll(" (requested)");
}

fn renderServiceList(ctx: *mere.Context, phase: ?ui.Phase, entries: []const mere.services.ListEntry) void {
    emit.resultFmt(ctx, phase, "{s:<24}{s:<14}{s}", .{ "Service", "Status", "OnBoot" });
    emit.resultFmt(ctx, phase, "{s:<24}{s:<14}{s}", .{ "-------", "------", "------" });
    for (entries) |entry| emit.resultFmt(ctx, phase, "{s:<24}{s:<14}{s}", .{ entry.name, entry.state, entry.boot_state.label() });
}

fn renderServiceDetail(ctx: *mere.Context, phase: ?ui.Phase, detail: *const mere.services.StatusDetail) void {
    emit.resultFmt(ctx, phase, "  Service: {s}", .{detail.name});
    emit.resultFmt(ctx, phase, "     Type: {s}", .{detail.kind.label()});
    emit.resultFmt(ctx, phase, "   OnBoot: {s}", .{detail.boot_state.label()});
    emit.resultFmt(ctx, phase, "   Status: {s}", .{detail.state});
    for (detail.dependencies.items, 0..) |dep, i| {
        emit.resultFmt(ctx, phase, "{s}: {s}", .{ if (i == 0) "  Depends" else "         ", dep });
    }
    if (detail.kind != .daemon) return;
    if (detail.pipeline) |pipeline| emit.resultFmt(ctx, phase, " Pipeline: {s}", .{pipeline});
    if (detail.log_dir) |log_dir| emit.resultFmt(ctx, phase, "     Logs: {s}", .{log_dir});
}

fn issueKindLabel(kind: mere.verify.IssueKind) []const u8 {
    return switch (kind) {
        .store => "store",
        .profile => "profile",
        .gc_roots => "gc-roots",
        .trust => "trust",
    };
}

fn renderChange(ctx: *mere.Context, phase: ?ui.Phase, change: *const Change) void {
    // The plans were printed as they were computed; only what follows the
    // work is left.
    const file = change.applied_from orelse return;
    const segments = [_]ui.Segment{
        .{ .text = "profile ", .kind = .normal },
        .{ .text = "applied", .kind = .success },
        .{ .text = ": ", .kind = .normal },
        .{ .text = file, .kind = .detail },
        .{ .text = " → '", .kind = .normal },
        .{ .text = change.profile, .kind = .detail },
        .{ .text = "'", .kind = .normal },
    };
    emit.resultSegments(ctx, phase, &segments);
}

fn renderSearchHit(ctx: *mere.Context, phase: ?ui.Phase, hit: SearchHit) void {
    var release_buf: ui.DecimalBuffer = undefined;
    // A u32 has at most 10 digits.
    const release_text = ui.decimal(&release_buf, hit.release);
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
            .published => |named| if (named.current) |gen| {
                emit.resultFmt(ctx, phase, "{s}: gen-{d} ({d} generations)", .{ profile.name, gen, named.generations });
            } else {
                emit.resultFmt(ctx, phase, "{s}: root (single-root layout, {d} generations)", .{ profile.name, named.generations });
            },
            .empty => emit.resultFmt(ctx, phase, "{s}: (empty)", .{profile.name}),
            .broken => |broken| emit.resultFmt(ctx, phase, "{s}: broken, {s} ({d} generations)", .{ profile.name, broken.reason, broken.generations }),
            .unreadable => |reason| emit.resultFmt(ctx, phase, "{s}: unreadable, {s}", .{ profile.name, reason }),
        }
    }
}
