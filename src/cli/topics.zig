//! The guides `mere help <topic>` shows: what a person or an agent needs to
//! know about mere that no single command's help says.
//!
//! Every line of a topic that starts, after its indent, with "mere " is a
//! command, up to the first two spaces; so is anything between single
//! quotes that starts with "mere ". Tests check each against the command
//! tree, so a topic cannot name a command or flag that does not exist.

const std = @import("std");

pub const Topic = struct {
    name: []const u8,
    /// One line, for the list of topics.
    summary: []const u8,
    /// The guide, ending with a newline.
    text: []const u8,
};

pub const all = [_]Topic{
    .{ .name = "roots", .summary = "Where mere keeps everything, and using a root other than /", .text = roots },
    .{ .name = "profiles", .summary = "The system profile, named profiles, generations and rolling back", .text = profiles },
    .{ .name = "trust", .summary = "Which signatures mere checks, and who decides which keys it trusts", .text = trust },
    .{ .name = "recipes", .summary = "Building packages from a recipe and installing them from a local repository", .text = recipes },
};

/// Every topic's name, for suggesting the nearest to an unknown one.
pub const names = blk: {
    var list: [all.len][]const u8 = undefined;
    for (all, &list) |topic, *name| name.* = topic.name;
    break :blk list;
};

/// The topics' names as a list in prose: "a, b, c or d".
pub const name_list = blk: {
    var text: []const u8 = "";
    for (all, 0..) |topic, i| {
        const sep = if (i == 0) "" else if (i == all.len - 1) " or " else ", ";
        text = text ++ sep ++ topic.name;
    }
    break :blk text;
};

pub fn find(name: []const u8) ?*const Topic {
    for (&all) |*topic| {
        if (std.mem.eql(u8, topic.name, name)) return topic;
    }
    return null;
}

/// A minimal recipe that builds: shown in `recipes`, and parsed by a test.
/// Without `depends` its phase would have no shell to run in.
pub const minimal_recipe =
    \\recipe {
    \\    name "hello"
    \\    version "1.0"
    \\    release 1
    \\    description "Prints a greeting"
    \\    archs "x86_64" "aarch64"
    \\    depends "busybox"
    \\}
    \\
    \\install {
    \\    script r#"
    \\        mkdir -p "${DESTDIR}/usr/bin"
    \\        printf '#!/bin/sh\necho hello\n' > "${DESTDIR}/usr/bin/hello"
    \\        chmod 755 "${DESTDIR}/usr/bin/hello"
    \\    "#
    \\}
    \\
    \\package "hello" {
    \\    files "usr/bin/hello"
    \\}
    \\
;

const roots =
    \\Roots
    \\
    \\A root is the directory tree mere manages. Everything mere keeps lives
    \\under <root>/mere: package contents, profiles, configuration,
    \\repository metadata and local builds.
    \\
    \\The root is / unless --root or MERE_ROOT names another; --root wins.
    \\Any other root is a separate installation with its own store,
    \\profiles, configuration and keys, and commands run on one never touch
    \\another. Inside 'mere shell' and 'mere dev build recipe.kdl' the root
    \\is seen at /mere.
    \\
    \\What <root>/mere holds:
    \\  config.kdl   repositories and settings; only root may change it
    \\  store/       package contents, one directory per package build;
    \\               any user may add a signed package, none may remove
    \\               another's
    \\  profiles/    every profile and its generations (mere help profiles)
    \\  gc-roots/    what 'mere store clean' must keep; root only
    \\  cache/       downloaded packages and repository metadata
    \\  keys/        public keys for every user of the root; a key is
    \\               trusted only by its fingerprint (mere help trust)
    \\  dev/         local repositories, build workspaces and outputs
    \\               (mere help recipes)
    \\
    \\Each user also has ~/.mere/keys, for signing keys, and
    \\~/.mere/trusted.kdl, for the keys they trust for local repositories.
    \\
    \\Starting a root:
    \\  mere --root /srv/test store init -n   show what it would create
    \\  mere --root /srv/test store init      create it, with the official
    \\                                        repository and its key
    \\  mere --root /srv/test doctor          check that it is ready
    \\
    \\'mere store init --no-defaults' creates the directories only, for a
    \\root meant for local builds.
    \\
;

const profiles =
    \\Profiles
    \\
    \\A profile is a set of installed packages, presented as a /usr tree of
    \\links into the store. Every change to a profile builds a new
    \\generation and makes it the profile's current one, so the generations
    \\before it stay available to return to.
    \\
    \\The system profile is the machine's /usr. Only root changes it, and
    \\activating one of its generations also applies the /etc defaults,
    \\boot files and services it carries. Commands act on it unless given
    \\-p <name>.
    \\
    \\A named profile belongs to the user who created it, and changes
    \\nothing outside itself. Only that user may change it; not even root
    \\may. Use it with 'mere shell -p dev', or run a single command in it
    \\with 'mere shell -p dev -- make check'.
    \\
    \\A profile.kdl in a project directory describes an environment.
    \\'mere shell' run there builds a profile from the file, named after its
    \\contents, and enters it. 'mere profile lock' writes what the file
    \\resolved to back into it, so the environment stays the same.
    \\
    \\Working with profiles:
    \\  mere install -p dev jq          add packages; creates dev if needed
    \\  mere profile list               every profile, with its current
    \\                                  generation
    \\  mere history -p dev             each generation and what it changed
    \\  mere rollback -n -p dev         show what returning to the previous
    \\                                  generation would change
    \\  mere rollback -p dev            return to it
    \\  mere store generation keep -p dev 3
    \\                                  keep generation 3 through cleanup
    \\
    \\'mere store clean' keeps each profile's current generation, its most
    \\recent ones (two by default) and those kept as above, and removes the
    \\others along with store contents nothing kept uses.
    \\
;

const trust =
    \\Trust
    \\
    \\Mere installs only what a key it trusts has signed. A key is known by
    \\its fingerprint, the BLAKE3 hash of its public key; the name of a key
    \\file means nothing. Public keys are looked up in <root>/mere/keys and
    \\~/.mere/keys.
    \\
    \\Remote repositories are trusted by the root's administrator. Each
    \\repo in <root>/mere/config.kdl lists its trusted-fingerprints, and its
    \\metadata must be signed by one of those keys: metadata that does not
    \\verify is an error, never used. 'mere store init' configures the
    \\official repository and installs its key.
    \\
    \\Local repositories, under <root>/mere/dev/repo, are trusted by each
    \\user: a trusted-fingerprint line in ~/.mere/trusted.kdl for each key.
    \\A local repository signed by a key that is not listed there is
    \\skipped, not an error.
    \\
    \\Every package is signed as well, and its signature is checked against
    \\the keys its repository trusts before the package enters the store.
    \\
    \\Repository metadata is refreshed and verified when a command needs it.
    \\A user who cannot write the shared copy keeps a verified one under
    \\~/.cache/mere.
    \\
    \\Signing packages of your own:
    \\  mere dev key generate           create ~/.mere/keys/mere.key and
    \\                                  mere.pub
    \\  mere dev key fingerprint ~/.mere/keys/mere.pub
    \\                                  the fingerprint to add to
    \\                                  ~/.mere/trusted.kdl
    \\  mere dev import myrepo          sign packages into the local
    \\                                  repository myrepo with that key
    \\
    \\Checking:
    \\  mere sync                       refresh and verify repository
    \\                                  metadata
    \\  mere doctor                     report a repository with no trusted
    \\                                  key installed
    \\  mere store verify               check the signatures and contents
    \\                                  of the store
    \\
;

const recipes =
    \\Recipes
    \\
    \\A recipe, usually recipe.kdl, says how to build packages: the sources
    \\and their BLAKE3 hashes, the shell scripts of the prepare, build,
    \\check and install phases, and which installed files go into which
    \\package. Each phase runs with /bin/sh -e in an isolated namespace
    \\whose /usr holds only the packages the recipe depends on, so even the
    \\shell and its tools must come from one of them.
    \\
    \\A minimal recipe, with no sources, that builds:
    \\
    \\
++ indent(minimal_recipe) ++
    \\
    \\A source is a URL or a file beside the recipe, with its hash:
    \\
    \\    source "https://example.org/hello-${recipe.version}.tar.gz" {
    \\        blake3 "<64 hex digits>"
    \\    }
    \\
    \\Building and installing locally:
    \\  mere dev hash hello-1.0.tar.gz  the hash of a source
    \\  mere dev validate recipe.kdl    check a recipe without building it
    \\  mere dev build recipe.kdl       build it; the packages go to
    \\                                  <root>/mere/dev/outputs
    \\  mere dev import myrepo          sign them into the local repository
    \\                                  myrepo, creating it if needed
    \\  mere install -p dev hello       install from it, once you trust its
    \\                                  key (mere help trust)
    \\
;

/// `text` with every non-empty line indented by four spaces.
fn indent(comptime text: []const u8) []const u8 {
    comptime {
        @setEvalBranchQuota(100_000);
        var out: []const u8 = "";
        var lines = std.mem.splitScalar(u8, text, '\n');
        var first = true;
        while (lines.next()) |line| {
            if (!first) out = out ++ "\n";
            first = false;
            if (line.len > 0) out = out ++ "    " ++ line;
        }
        return out;
    }
}

/// The commands a topic's text names, as `commandsIn` finds them.
pub const CommandIterator = struct {
    lines: std.mem.SplitIterator(u8, .scalar),
    /// The rest of the current line, for quoted commands after the first.
    rest: []const u8 = "",

    pub fn next(self: *CommandIterator) ?[]const u8 {
        while (true) {
            if (nextQuoted(&self.rest)) |command| return command;
            const line = self.lines.next() orelse return null;
            const trimmed = std.mem.trimStart(u8, line, " ");
            if (trimmed.len < line.len and std.mem.startsWith(u8, trimmed, "mere ")) {
                self.rest = "";
                const end = std.mem.indexOf(u8, trimmed, "  ") orelse trimmed.len;
                return std.mem.trimEnd(u8, trimmed[0..end], " ");
            }
            self.rest = line;
        }
    }

    fn nextQuoted(rest: *[]const u8) ?[]const u8 {
        while (std.mem.indexOfScalar(u8, rest.*, '\'')) |open| {
            const after = rest.*[open + 1 ..];
            const close = std.mem.indexOfScalar(u8, after, '\'') orelse {
                rest.* = "";
                return null;
            };
            rest.* = after[close + 1 ..];
            const quoted = after[0..close];
            if (std.mem.startsWith(u8, quoted, "mere ") or std.mem.eql(u8, quoted, "mere")) return quoted;
        }
        rest.* = "";
        return null;
    }
};

/// The commands `text` names: indented lines that start with "mere ", up to
/// two spaces, and quoted text that starts with "mere ".
pub fn commandsIn(text: []const u8) CommandIterator {
    return .{ .lines = std.mem.splitScalar(u8, text, '\n') };
}

test "a topic's commands are found on indented lines and in quotes" {
    var it = commandsIn(
        \\Use 'mere shell -p dev', or 'mere shell'; 'not mere'.
        \\  mere sync                 refresh
        \\  mere store generation keep -p dev 3
        \\mere at the start of a line is prose
        \\
    );
    try std.testing.expectEqualStrings("mere shell -p dev", it.next().?);
    try std.testing.expectEqualStrings("mere shell", it.next().?);
    try std.testing.expectEqualStrings("mere sync", it.next().?);
    try std.testing.expectEqualStrings("mere store generation keep -p dev 3", it.next().?);
    try std.testing.expect(it.next() == null);
}

test "every topic has a unique name, a summary and text that ends a line" {
    for (all, 0..) |topic, i| {
        try std.testing.expect(topic.summary.len > 0);
        try std.testing.expect(std.mem.endsWith(u8, topic.text, "\n"));
        try std.testing.expect(find(topic.name) == &all[i]);
        // No line is wider than a terminal.
        var lines = std.mem.splitScalar(u8, topic.text, '\n');
        while (lines.next()) |line| {
            errdefer std.debug.print("too wide in '{s}': {s}\n", .{ topic.name, line });
            try std.testing.expect(line.len <= 79);
        }
    }
    try std.testing.expect(find("nonesuch") == null);
    try std.testing.expectEqualStrings("roots, profiles, trust or recipes", name_list);
}
