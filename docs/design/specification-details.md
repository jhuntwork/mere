# Specification Details

This document contains detailed design specifications that supplement the main `README.md` document.
These are authoritative implementation details for specific subsystems.

---

## Consumers and the Interface Contract

The sections below specify subsystems. This one states what any consumer of Mere may rely on, so that those sections can be read as consequences of a stated model rather than as independent choices.

Mere is driven by people at a terminal, by scripts, by CI, and by automated callers including AI agents. These differ in ways that matter to the interface, and the differences are properties rather than categories — a shell script in a CI job and an agent share most of them, and a human running the same command twice a year shares more of them than one might expect.

**A consumer may have no continuity of memory.** It may arrive knowing nothing of prior invocations, or holding a lossy summary of them. Therefore:

- Current state MUST be discoverable by reading the filesystem, without being told what was true previously. This is what "filesystem as truth" buys, and it is the property most worth protecting.
- Identifiers that a consumer may record and later act on MUST remain valid when read back. Content hashes and generation numbers qualify; phrases resolved at use time, such as "the current generation" or "the latest version", do not, and MUST NOT be the only way to name a thing.
- Operations SHOULD be safe to repeat. A consumer that cannot tell whether its previous call took effect will call again.

**Concurrency is normal.** Several consumers may operate against one root at the same time, and one of them may be blocked on something slow and external while holding whatever it holds. Therefore:

- A mutating operation MUST either serialize correctly or fail cleanly. It MUST NOT corrupt state under contention, and it MUST NOT depend on being the only operation running.
- Contention MUST be reported rather than silently waited out forever or resolved by force.
- An operation that acts on a state it observed earlier SHOULD be expressible as "apply only if the state is still what I saw", so a loser can re-derive instead of clobbering.

**Abandonment is expected, not exceptional.** Consumers are interrupted, killed, cancelled, and timed out as a matter of course. Therefore in-flight work MUST have a discoverable owner and MUST be reclaimable once that owner is gone — specified for scratch directories in §4.3.

**A consumer's authority is bounded, and its inputs are not trusted.** Every consumer acts partly on text it has read: package names and descriptions, recipe contents, build output, search results. That text is authored elsewhere and may be hostile, and this is true of a shell script parsing output as much as of a model reading it. Therefore:

- What a consumer is permitted to do MUST NOT be derivable from what it has read. Authority comes from where it runs and as whom — the root prefix in use, file ownership, privilege — never from what the operation asks for.
- Verification MUST NOT be satisfiable by the artifact being verified. Trust is anchored in configured fingerprints and local keys (§9.2, §9.10), and a package cannot nominate the key that admits it.

### Same input, same effect

Because a consumer may not remember its own past and may not be the only one running, an invocation SHOULD depend only on its arguments and on state it can observe. Behaviour that varies with ambient context — the working directory, elapsed time since some earlier action, what a previous invocation happened to leave behind — makes the same command mean different things on different runs for reasons not visible in the command. Where such conveniences exist for interactive use, they SHOULD be resolvable to an explicit form.

### Repository metadata refresh

Repository-dependent operations use an availability-first automatic refresh policy suitable for a rolling distribution:

- By default, a remote repository is refreshed when its last successful refresh is older than `sync-interval`. A cache inside the interval is reused quietly.
- `--sync` forces a refresh attempt regardless of the interval. On ordinary operations, a failed attempt MAY fall back to the prior verified cache and MUST warn with its age.
- `--no-sync` performs no remote metadata refresh. It MUST still verify cached metadata before use and MUST fail or skip that repository when no verified cache exists. It does not prohibit downloading a selected package archive.
- `--sync` and `--no-sync` are mutually exclusive invocation errors.
- `mere sync [repositories...]` is strict: it refreshes all enabled repositories, or only the named enabled repositories, regardless of interval. Local repositories are signature-verified. Any requested repository that cannot be refreshed or found makes the command fail, while the previous verified cache remains intact.
- Search follows the same policy. It MAY return partial results from repositories with usable verified metadata, MUST warn about unavailable repositories, and MUST fail when none can be searched.

`sync-interval` is expressed in seconds and MAY be configured globally or per repository. `sync-ttl` remains accepted as a read-only compatibility alias; Mere writes only `sync-interval`, because reaching the interval triggers an attempt rather than invalidating cached metadata. A last-refresh timestamp in the future MUST NOT suppress refresh. Repository selection, policy application, verification, and per-repository outcomes MUST be implemented by one core repository-set operation shared by package resolution, search, and standalone sync; command handlers only select policy and render those outcomes. Refresh check, download, verification, and publication MUST serialize per repository so unrelated repositories do not block one another.

### Self-description

`mere describe` writes a machine-readable description of the command surface to stdout, so a consumer can learn the interface at runtime instead of being told about it out of band. It reports the program name, the running version, global flags, and the command tree with each command's group, positional arguments, flags — including each flag's type, short form, value name, default, and whether it is required — and examples. Each example is a complete invocation with what it does, the same examples `--help` shows; a preview comes before the change it previews, and every example is checked to parse as an invocation of its own command, so none can outlive a renamed command or flag. It also describes what `--json` writes: each command's result, the fields of every result, and the error codes and classes (see "Machine-readable results").

The output is JSON. Mere reads KDL but has no KDL writer, and this document exists to be parsed by other tools rather than edited by hand.

Requirements on the output:

- It MUST carry a `schema_version`. Additive fields do not change it; a change that would break a consumer parsing the document MUST bump it.
- Ordering MUST be deterministic, not hash order. Two runs of the same binary MUST produce byte-identical output, so a consumer diffing it sees only real changes.
- Hidden commands MUST be omitted, matching `--help`.
- `describe` MUST describe itself. It is an ordinary registered command rather than a specially intercepted one, so it appears in `--help` and in its own output; a self-description facility that cannot be discovered is of little use.

`mere help <topic>` gives what no single command's help can: a short guide to roots, profiles, trust or recipes, each ending with the commands that act on it. `help` where a command would be is itself a command: `mere help` alone shows the list of commands, `mere help <command>` shows that command's help as `--help` does, and a name that is neither a topic nor a command is a usage error that suggests the nearest of either. `help` after a command still asks for that command's help. Every command a topic names is checked to parse as an invocation, as examples are.

`mere` with no command, alone or with only global flags, orients instead of listing every command. It shows the version and the root. On a root that is not initialized it shows how to start it. On one that is, it shows the system profile's current generation and package count, the named profiles, each repository with the age of its metadata, and a fixed list of common commands, all with `--root` when one was given. It reads only what is on disk, without the network or the store lock. A part it cannot read is shown with the reason, and it exits 0. It is text for people: `mere --json` with no command stays a usage error, since `mere profile list --json` and `mere doctor --json` already give the same facts.

The description covers the command surface only. Schemas for on-disk artifacts — manifests, profile state, repository databases — are specified in this document and are not yet emitted in machine-readable form.

### Output streams

stdout carries only a command's result: what it was asked to report, or what it changed. Examples are search hits, a profile or generation listing, the `store verify` report, a plan of package changes, and the generation an operation activated. Everything else goes to stderr: phase and step headers, progress, informational logs, warnings, errors and their hints. A consumer that captures stdout therefore gets the result and nothing else, and the exit status says whether the command succeeded.

- A failed command writes its error to stderr. It MAY also write a partial result to stdout when the result is a report of problems, as `store verify` does.
- Each stream is styled only when it is a terminal, so piping stdout yields plain text even when stderr is a terminal.
- While another program owns stdout, as with `mere shell -- command`, Mere writes its result to stderr as well.
- The text of the result is for people and MAY change between releases. A consumer that needs a stable format uses `--json` for results and `mere describe` for the command surface.

### Machine-readable results

The global flag `--json` replaces a command's result on stdout with one JSON document. It may appear anywhere before `--`, like `--root`.

- Under `--json`, stdout MUST carry exactly one JSON document and a newline for every invocation, whether it succeeds or fails, including a failure to parse the invocation or to set up before it runs. If the document cannot be written, Mere exits 1 and writes nothing more to stdout, so the outcome of a command that changes state is then unknown.
- stderr is unchanged: progress, warnings, the error line and its notes still go there. The human form of the result is not written anywhere.
- Every document has `schema_version`, `ok`, and `command`: the command path joined with spaces, or null when the invocation failed before a command was identified.
- On success, `result` holds the command's result. It is always an object, never a bare array, so fields can be added beside a list.
- On failure, `exit` is the process's exit status and `error` holds the failure: `code` (an `errors.Code` tag), `class` (its exit class), `message`, and `subject`, `detail`, `frames` and `hint` as the human error line and notes show them. Absent parts are null, and `frames` is `[]`. A failure Mere has no code for is `failed`, with the class its exit status names. When the failure is the command's answer, such as `store verify` finding issues, the document also carries `result`, the report the command was asked for.
- A command without a machine-readable result refuses `--json` before doing anything, with code `json_unsupported` and exit status 2. So do `--help`, `--version` and `mere help <command>`, which are text for people. `mere help <topic>` supports `--json`, and `mere --json help` gives every topic.

`mere describe` is the reference for what each document holds. Each command that supports `--json` carries a `result`, naming an entry in the top-level `results`, which gives that result's fields and types. They are derived from the types Mere writes, so they cannot drift from the output. The top-level `errors` gives a failure's fields, every code with its class, and every class with its exit status. `describe` itself supports `--json`: its result is its own document.

Within a `schema_version`, fields and enum values are only added. Removing, renaming or retyping one MUST bump it. A consumer SHOULD ignore fields it does not know.

### Exit status

A consumer branches on exit status before it reads anything, so the codes are part of the interface whether or not they were designed as one. What Mere returns:

| Code | Meaning |
| --- | --- |
| 0 | Success. Also returned when help was explicitly requested. |
| 1 | The operation failed, and nothing more specific applies. |
| 2 | The invocation was wrong: unknown command, missing argument, invalid flag, an argument that failed validation, or a package no repository has. |
| 3 | Refused: the request is understood but cannot be carried out as asked — dependencies cannot be satisfied, or other packages need one being uninstalled. Not worth retrying unchanged. |
| 4 | Trust or integrity: a signature, key or hash did not verify, or data is corrupt. Never worth retrying blindly. |
| 5 | Transient: the network failed, or a lock was held. Worth retrying. |
| 6 | Not ready: a precondition is missing — the root is not initialized, the profile or generation does not exist, no signing key, user namespaces unavailable. Worth retrying after the hint's command. |
| 12 | A resource was exhausted — memory, disk, or file descriptors. |
| 13 | Permission was denied. |
| 130 | Interrupted. |

The two-digit codes are the `errno` values they correspond to, `ENOMEM` and `EACCES`; 130 is the shell's 128 + `SIGINT`. Each failure has a code (`errors.Code`) that decides its class; a call site that knows more than the error name records the code with `Context.failWith`, and any other error is classified by name in one table, so an error's identity does not depend on which command surfaced it. `mere sync` exits with the class every failed source shares, and 1 when they differ. A failure that has a next step prints it on a `fix:` line. A failure whose code is not `failed` names that code on a `see: mere explain <code>` line, with the command's `--root` so that the explanation's fix names the same root (usage errors found before the command runs have no such line): `mere explain <code>` says what the code means, its class and exit status, what usually causes it and what to do, and `mere explain` lists every code. Every code has an explanation, so adding one without it fails the build.

Requirements:

- A consumer MUST be able to distinguish "the invocation was wrong" from "the operation failed". The first is never worth retrying with the same arguments and the second may be.
- Adding a code is additive. Changing what an existing code means is not, and deserves the deliberation a format change gets, because a consumer's retry logic is written against it.

### Current conformance

This contract is a design commitment, and Mere does not yet meet all of it. Known gaps, recorded here so they are not mistaken for intent:

- **Ambient profile selection.** `mere shell` still resolves a profile from the working directory (§15.12), so the selected profile is not always visible in the invocation. Repository refresh is explicit: repository-dependent commands automatically refresh on a configured interval and expose `--sync` and `--no-sync`; `mere sync` is the strict standalone operation.
- **Concurrency granularity.** All mutating operations serialize on one exclusive lock per root. This is correct but coarse: unrelated work blocks, and there is no way to express "apply only if the profile is still at generation N".
- **Self-description.** The command surface is machine-readable via `mere describe`. The schemas of on-disk artifacts are not, and the gap is uneven. A generation's `profile.kdl` (§6) is KDL, so a consumer can read which packages a generation selected and at which content hashes without being told anything. A package manifest (§17) and a realization manifest are hand-rolled binary encodings behind `MEREMFST` and `MERERLZ1` headers, and neither can be read without being told its shape out of band.
- **No record of action.** Mere keeps no account of what it did, so a consumer cannot reconstruct its own prior operations, and an operator cannot audit another consumer's.
- **Failure identity.** Errors that reach a command boundary without a record, or whose name is not in the classification table, still return 1. A layer that replaces an error with a different one leaves the lower record behind as stale; the boundary drops it, and the failure falls back to the new error's generic message and class.

One deliberate exception to "state is inspectable via filesystem": scratch ownership (§4.3) is an `flock` held on a directory, which is process state rather than on-disk state and is therefore not visible to `ls`. This is accepted because the alternative — a marker file — either enters a store object's payload and changes its identity, or becomes debris needing its own reclamation. Liveness is a property of a running process, and encoding it on disk misrepresents it.

---

## Format Versions and Compatibility

Mere persists a number of formats, several of which are signed or content-addressed and therefore cannot be reinterpreted after the fact. This section records what exists, which variants are still written, and which are accepted only for reading, so that the cost of supporting each is visible in one place rather than distributed across fallback branches.

| Format | Location | Discriminator | Written | Accepted |
| --- | --- | --- | --- | --- |
| Store content hash (§1) | store path name | manifest format and `schema_version` | v4 | v1, transitional, v2, v3, v4 |
| Package manifest (§17) | `.mere/manifest.v1` through `.mere/manifest.v5` | `schema_version` field and filename | v5 | v1, v2, v3, v4, v5 |
| Manifest signature (§5) | `.mere/manifest.vN.sig` | manifest format; v4/v5 envelope magic/version/algorithm | domain-separated v2 envelope | legacy raw Ed25519, domain-separated v2 |
| Key file | `*.pub`, `*.key` | `MEREKEY` magic, version and algorithm bytes | v1 / Ed25519 | v1 / Ed25519 |
| Generation manifest (§6) | `<generation>/` | `schema_version` field | 2 | 2 only |
| Realization manifest | `<generation>/realization.v1` | `schema_version` field | 1 | 1 only |
| Repository database (§9.4) | `repo.db` | `schema_version` table | 1 | 1 |
| Projection index | `.mere/projection.v1` | filename | v1 | v1 |
| GC roots layout (§12) | `/mere/gc-roots/` | **none** | current | current |
| System layout (§22) | `/mere/` | **none** | current | current |
| Named profile layout (§15.3.1) | `/mere/profiles/<name>/` | `current` (generational), a `root/` directory (single root), or a generation whose manifest lacks `generation` (interrupted conversion) | generational | generational, single root (read-only, until converted) |

Requirements:

- A persisted format SHOULD carry an explicit version discriminator. Directory layouts remain structural, while newly written manifest signatures carry an envelope discriminator. Legacy v1-v3 manifest signatures remain accepted as raw Ed25519 only because their manifest filename and schema freeze that historical verification contract.
- A reader MUST reject a version it does not recognize rather than attempt to interpret it. Generation and realization manifests do this strictly, accepting only the current schema; a store object or package manifest is instead tried against each accepted variant.
- A variant that is no longer written MUST be recorded here as read-only, together with what produced it. The store hash has two such variants: v1 predates metadata-aware identity, and the transitional variant exists only for packages built by the released but unversioned metadata-aware implementation. The single-root named profile layout is a third: releases before named profiles became generational wrote it, and §15.3.1 says how it is read and converted.
- Accepting a variant is a standing cost. Every accepted store-hash variant is a fallback that each verification path must carry, and dropping one invalidates store objects on existing systems. Adding or removing acceptance is therefore a deliberate release decision, not an implementation detail.

**Normative invariant**: A content-addressed or signed artifact MUST NOT change meaning under a fixed discriminator. Changing what a hash covers, or what a signature is computed over, requires a new variant rather than a redefinition of the existing one.

---

## Store and Content Hashing

### 1. Store Hash Byte-Level Format

The store path is `<hash>-<name>-<version>` where hash is BLAKE3 of the realized payload.

**Algorithm**: Use a single incremental BLAKE3 hasher. V1 and the transitional identity have no domain prefix; v2 begins with `mere-store-content-v2\0`, v3 with `mere-store-content-v3\0`, and v4 with `mere-store-content-v4\0`. Walk entries in deterministic (lexicographic) order. For each entry, feed a canonical record with explicit length-prefixed boundaries.

**Record format per entry**:
```
entry_tag       = 0x01 (1 byte)
path_len        = u32 LE
path            = UTF-8 bytes, '/' separators, no leading slash
type_tag        = 1 byte: 0x10=file, 0x11=dir, 0x12=symlink

For v3, after type_tag when type is file or directory:
  special_bits  = 1 byte: (mode & 07000) >> 9

For v4, after type_tag when type is file or directory:
  canonical_mode = u16 LE: mode & 07555

If file (0x10):
  exec_bit      = 1 byte: 0x00 (not executable) or 0x01 (executable)
  content_len   = u64 LE
  content       = raw file bytes (streamed)

If symlink (0x12):
  target_len    = u32 LE
  target        = symlink target bytes

If dir (0x11):
  (no content fields; v3/v4 retain the mode field described above)
```

**Rules**:
- Entries sorted lexicographically by path before hashing
- Empty directories ARE included (hash their entry record)
- Path uses forward slash separators, no leading slash (e.g., `usr/bin/foo`)
- Type tag distinguishes file vs directory with same name
- No implicit concatenation - all fields explicitly length-prefixed or fixed-size

**Store path format**:
- Hash is **64 lowercase hex characters** (full BLAKE3 output, not truncated)
- Store path is `<hash>-<name>-<version>` with **no release number**
- Example: `/mere/store/9f2c3a...64chars...-nginx-1.24.0/`

**Metadata location**:
- `.mere/manifest.v1` through `.mere/manifest.v5` and their signatures are excluded from the content hash (see spec #4) because the selected manifest contains the hash it describes and its signature authenticates that manifest
- `.mere/meta.kdl` is canonical package intent metadata and **is included in the content hash**
- `.mere/projection.v1` is a derived index and **is excluded from the content hash**; it is generated when the package is built. A matching content hash says nothing about it, so whatever admits an object to the store or a repository MUST check that it lists exactly the payload's paths. For an object already in the store, whose payload has just been verified, a wrong index is replaced with one derived from the payload
- The `content_hash` field in the manifest and the hash in the store path are **identical** (same 32 bytes, displayed as 64 hex chars in path)

#### 1.1 Content Identity Invariants

The store content hash **MUST** incorporate:
- File bytes
- Path names
- File type (file / directory / symlink)
- setuid, setgid, and sticky bits on files and directories (v3 and v4)
- User/group/other read and execute permission classes on files and directories (v4)

The store content hash **MUST NOT** incorporate:
- Write permission bits (v4 normalizes them away because admission removes them)
- Ownership (uid/gid)
- Timestamps
- ACLs or extended attributes

**Normative invariant**: Two v4 payloads that differ only in write permission bits or ownership are considered *identical content*. Two v4 payloads that differ in a read, execute, setuid, setgid, or sticky bit are different content. Earlier variants retain their frozen identity rules.

Implementations MUST preserve extracted permission bits when unpacking archives. V4 authenticates the canonical post-hardening mode `mode & 07555` for files and directories; symlink modes do not participate. Ownership remains outside identity because privileged and unprivileged admission intentionally establish different owners.

---

### 2. Package Filename Parsing

Package filenames are `<name>-<version>-<release>-<arch>-<archive_hash>.pkg.tar.zst`.

**Rule**: Package filenames are **not intended to be parsed**. The filename format is a human-readable label only. All machine parsing uses the metadata inside the package (`manifest.v1`), not the filename.

**Normative rules**:
- Hyphens are allowed in package names and versions
- No parsing ambiguity exists because we don't parse filenames
- Tools read `manifest.v1` for name, version, release, arch, and the complete package `content_hash`

---

### 3. Version Comparison Algorithm

**Algorithm**: Arch/pacman-style `vercmp` with epoch and tilde extension.

**Comparison order**: `(epoch, version, release)` tuple comparison
1. **Epoch** (optional): Integer prefix `N:` (e.g., `1:2.0.0`), default is `0` if omitted
2. **Version**: Compared using vercmp algorithm (see below)
3. **Release**: Integer tie-breaker (e.g., the `1` in `1.0.0-1`)

**vercmp algorithm**:
- Split version string into runs of digits and non-digits
- Compare runs left-to-right:
  - Digit runs: compare as integers (leading zeros ignored)
  - Non-digit runs: compare lexicographically (ASCII)
- Longer version wins if all compared runs are equal

**Tilde for pre-releases**:
- `~` sorts before everything, including empty string
- `1.0~rc1 < 1.0~rc2 < 1.0`

**Examples**:
- `1.0 < 1.1 < 1.2 < 1.10` (numeric comparison)
- `1.0~alpha < 1.0~beta < 1.0~rc1 < 1.0` (tilde pre-release)
- `1:1.0 > 2.0` (epoch wins)
- `1.0-1 < 1.0-2` (release tie-breaker)

---

### 4. Content Hash and Metadata

The store content hash identifies the complete immutable Mere store object: its realized payload plus canonical package intent metadata. Metadata (`manifest.v1`) binds to that hash but is not part of it.

**Rule**: Compute `content_hash` over the realized package payload and `.mere/meta.kdl`, excluding the self-referential manifest files and the derived projection index. This prevents metadata-only changes—such as adding or changing dependencies, provisions, or service definitions—from colliding with an earlier immutable store object and silently retaining stale behavior.

**Included in content hash**:
- All realized payload entries
- `.mere/meta.kdl`, in its canonical serialized form

**Excluded from content hash**:
- `.mere/manifest.v1` (package manifest, which contains `content_hash`)
- `.mere/manifest.v1.sig` (signature over the excluded manifest)
- `.mere/projection.v1` (derived projection index)

Only these explicitly listed derived/authentication files are excluded. Other unexpected files under `.mere/` are included, so adding package metadata requires an intentional, specified format rather than silently bypassing store identity.

The package metadata must be generated before the final content hash is computed. The manifest and signature are written afterward or rewritten with that final hash.

---

### 4.1 Store Admission Protocol

The store supports **two-tier admission**: unprivileged users can add objects for personal use, while privileged operations publish objects for system use.

**Store Directory Setup**:
- `/mere/store` owned by `root:root`
- Mode `1777` (world-writable with sticky bit)
- Allows unprivileged addition, prevents unauthorized deletion

**Reference eligibility invariant**: Atomic admission makes `/mere/store/<hash>-<name>-<version>/` visible, but path existence alone does not establish that post-admission finalization completed. Mere MUST NOT return an object for profile or generation publication until its required finalization succeeds. Once eligible for reference, Mere does not mutate the object in place: user-owned objects have recursively non-writable files and directories, while system-published objects additionally use root ownership and filesystem immutable flags where supported.

#### Unprivileged Admission Steps

For unprivileged `mere install` or `mere dev build`:

1. **Verify manifest signature before touching the store**:
   - Partial-extract `manifest.v1` and `manifest.v1.sig` from the package archive
   - Verify Ed25519 signature over manifest bytes using trusted fingerprints
   - If verification fails, reject the package (no store changes)
   - Verify repository metadata binding for the selected package record:
     - `name`, `version`, `release`, and `arch` in repository DB MUST match `manifest.v1`
     - `content_hash` in repository DB MUST match `manifest.v1` content hash
   - Any DB↔manifest mismatch is a hard integrity error (reject with no store changes)

2. **Materialize into a temporary directory**:
   - Create a unique temp dir under `/mere/store/.incoming/<rand>/`
   - Using `.incoming/` ensures same-filesystem for atomic rename
   - Claim the directory under the scratch ownership protocol (§4.3) so it is reclaimable if this process dies before admission

3. **Extract payload and validate**:
   - Extract package contents to temp dir
   - Enforce symlink boundary rules (no escapes outside package root)
   - Read and validate canonical `.mere/meta.kdl`
   - Compute content hash from the realized payload and `.mere/meta.kdl`
   - Check `.mere/projection.v1` against the payload's paths

4. **Write manifest files to temp dir's `.mere/` subdirectory**:
   - Create `.mere/` directory in temp dir
   - Copy `manifest.v1` and `manifest.v1.sig` into `.mere/`
   - These files are excluded from content hash by design

5. **Atomically admit to final path**:
   - Final path: `/mere/store/<hash>-<name>-<version>/`
   - Admission is one atomic operation: `rename(temp_dir, final_dir)`
   - If `final_dir` already exists: treat as success (idempotent)
   - **Ownership**: Object remains owned by the unprivileged user

6. **Post-admission verification** (optional):
   - Not required for normal install once pre-verification + payload hash check succeeded
   - May be performed by explicit verification tools (`mere store verify`) or privileged hardening

7. **Finalize permissions**:
   - Make every regular file and directory, including the object root, read-only without following symlinks
   - Verify that no write bits remain
   - If traversal, permission change, or verification fails: fail the operation and do not return the object for profile publication

**Result**: A successfully finalized user-owned store object is suitable for personal profiles but NOT for system profiles. A final path left by interruption or failed finalization is admitted storage, not a profile-eligible object; a later operation must finalize it successfully before reuse.

#### Existing Store Object Fast-Path

If `/mere/store/<hash>-<name>-<version>/` already exists:

- The object is reusable only for the same complete content identity, including canonical `.mere/meta.kdl`
- A package with changed metadata produces a different `content_hash` and therefore a different immutable store path
- The existing object is never overwritten or augmented with metadata from a later package revision
- **Unprivileged**: MUST establish and verify the object's recursive read-only state before returning it for profile use. If the caller owns the object, Mere may repair interrupted finalization; an already read-only object requires no permission change. If finalization cannot succeed, reject the object. No additional content verification is required because the user is only affecting their own profile.
- **Privileged**: MUST harden the existing store object before referencing it in a system profile. An unprivileged user may have admitted this object previously; the privileged fast-path ensures it is root-owned, read-only, has valid symlink boundaries, has verified content hash and projection index, and has filesystem immutable flags set before any system generation uses it. If the object is already hardened (root-owned with immutable flags set), verification and hardening are skipped — the object was verified when first admitted.

This keeps installs fast for already-admitted complete identities while enforcing the trust boundary for system profiles.

#### Privileged Publication Steps

For privileged `sudo mere install` (system installation):

1. **Perform unprivileged admission** (steps 1-7 above) if object doesn't exist
   - May be performed by the privileged process itself
   - Or may reference an existing user-owned object

2. **Verify and harden** all referenced store objects:
   - Verify integrity and signatures of all store objects referenced by the operation
   - Recompute content hash from realized store path and compare against manifest (mandatory, not opt-in)
   - For each referenced store object:
     - Use `lstat`-based recursive traversal (MUST NOT follow symlinks outside boundary)
     - Change ownership to `root:root` recursively
     - Set read-only permissions recursively
     - Set filesystem immutable flag (`FS_IMMUTABLE_FL` via `FS_IOC_SETFLAGS` ioctl) on all files and directories recursively
     - Verify no symlinks escape the store object boundary
   - If the filesystem does not support immutable flags (e.g., tmpfs in containers): emit a single warning at the start of the operation and proceed without immutable flags. This is a correctness degradation, not a failure.

3. **Validate publication**:
   - Ensure all referenced store paths are now owned by `root:root`
   - Ensure all referenced paths reside within `/mere/store`
   - Ensure all files and directories have the immutable flag set (when filesystem supports it)
   - If any object cannot be verified or hardened: **fail the entire operation**

4. **Create system profile generation**:
   - Build generation directory with symlinks to published (root-owned) store objects
   - Write generation manifest
   - Atomically activate if requested

**Result**: System-owned (published) store objects suitable for system profiles.

**Normative Invariant**: No system profile or generation may reference unpublished (non-root-owned) store objects.

#### Collision Handling

If the final store path already exists when attempting rename:

1. Verify the existing directory's `manifest.v1.sig` is valid
2. If valid: retain the existing content and complete the required unprivileged or privileged finalization before returning it for profile use
3. If invalid: error (store corruption detected)

For privileged operations, additionally verify ownership:
- If object is already `root:root` owned: success (already published)
- If object is user-owned: proceed with hardening (change ownership to `root:root`)

#### Security Boundaries

**Unprivileged users can**:
- Add new objects (legitimate use for personal profiles)
- Delete their own objects (via GC or manual removal)
- Read all objects (store is world-readable)

**Unprivileged users cannot**:
- Delete or modify objects owned by other users (sticky bit protection)
- Delete or modify root-owned objects (ownership protection)
- Affect system profiles (activation enforces root ownership)

**Privileged operations can**:
- Publish user-owned objects (change ownership to root)
- Create system profiles referencing only root-owned objects
- Delete any objects during GC (respecting reachability rules)

**Remaining attack surface**: Unprivileged users can fill disk (DoS via disk exhaustion, mitigated by quotas if needed).

---

### 4.2 Manifest Location in Archives and Store

**In package archives** (`.pkg.tar.zst`), newly written packages contain:
- `.mere/manifest.v4` (manifest; store content-hash schema v3)
- `.mere/manifest.v4.sig` (domain-separated signature envelope)

**In store objects** (`/mere/store/<hash>-<name>-<version>/`), newly written packages contain the same two files. Readers continue to accept the corresponding v1, v2, and v3 manifest/signature pairs under their frozen legacy rules.

---

### 4.3 Scratch Ownership and Reclamation

Several operations create directories that are meaningful only while their creating process is alive:

- store staging directories under `/mere/store/.incoming/<rand>/` (§4.1 step 2)
- namespace session trees under the session base (§14.1)

Abnormal termination — a crash, `SIGKILL`, a cancelled or timed-out invocation — leaves these behind. Mere MUST treat abandonment as an expected outcome rather than an exceptional one, because a consumer that is killed mid-operation is normal, not rare: automated and agent-driven callers are routinely interrupted, and each interruption otherwise leaks a directory tree permanently. Without reclamation `.incoming` grows without bound in a world-writable directory that garbage collection never inspects.

**Ownership protocol**. A process claims a scratch directory by holding an exclusive `flock(2)` on **the directory's own file descriptor**, opened `O_DIRECTORY | O_NOFOLLOW`. The claim exists only as long as that descriptor does: it is held on the open file description, so it survives `execve` and is released by the kernel when the owning process exits for any reason. Liveness therefore requires no heartbeat, timeout, or pid check, and is immune to pid reuse.

The claim MUST NOT be represented by anything on disk — no lock file, no state file. A store staging directory *becomes* the store object via `rename(2)`, and its content hash is computed over exactly what it contains, so a marker inside it would enter the payload and change the object's identity; a marker beside it would be debris requiring its own reclamation. Locking the directory itself has neither problem, and the lock follows the inode across the rename that admits the object.

For namespace sessions the claim is made inheritable across `execve` (`FD_CLOEXEC` cleared), because the session remains in use for as long as the shell or build command runs and that command replaces the claiming process.

**Reclamation**. A process sweeping a scratch base directory MUST, for each child directory:

1. Skip it unless it is owned by the sweeping user, or the sweeper is privileged. Scratch bases may be world-writable and MUST NOT become a route to deleting another user's in-flight work. Ownership MUST be determined without following symlinks.
2. Attempt a non-blocking exclusive `flock` on the directory. Failure to acquire means the owner is live, and the directory MUST be left alone regardless of its age — a long extraction can leave a staging directory's own mtime well behind while the install is still running.
3. Acquiring the lock means no process owns the directory. It MAY then be removed, but only once its mtime is older than a grace period. Without an on-disk marker there is nothing to distinguish "abandoned" from "created moments ago and not yet claimed", so age closes that window.

Reclamation is opportunistic and MUST NOT fail the operation that triggers it: a directory that cannot be swept is left for a later sweep.

**Where sweeping occurs**:

- Garbage collection sweeps `/mere/store/.incoming/`. Store staging is no longer exempt from GC; only *live* staging is exempt, and liveness is determined by the lock rather than by the directory's name.
- Namespace session creation sweeps its session base before allocating a new session, so the tree is self-limiting without a separate command.

**Normative invariant**: A scratch directory whose owner is not alive is reclaimable by any process entitled to delete it. No scratch directory is permanently exempt from reclamation.

---

### 5. Signature File Binary Format

#### Legacy manifest signatures (v1-v3, read-only)

Manifest v1, v2, and v3 signatures are exactly 64 raw Ed25519 bytes over the exact encoded manifest bytes:

```text
signature = ed25519_sign(secret_key, manifest_bytes)
```

Their meaning is frozen. Readers MUST continue to verify them as raw signatures and MUST NOT reinterpret them as an envelope. New packages MUST NOT write this format.

#### Domain-separated manifest signature v2 (manifest v4)

Manifest v4 uses the following fixed-size envelope:

| Field | Size | Encoding |
| --- | ---: | --- |
| magic | 8 bytes | `MERESIG\0` |
| version | 2 bytes | little-endian `2` |
| algorithm | 2 bytes | little-endian `1` (Ed25519) |
| signature | 64 bytes | detached Ed25519 signature |

The signed message is:

```text
"MERE\0package-manifest\0signature-v2\0" || manifest_bytes
```

The fixed domain identifies both the object type and signing protocol. A v4 reader MUST require the exact envelope size, magic, version, and algorithm; unknown or malformed values MUST fail closed. It MUST NOT retry legacy verification. Conversely, v1-v3 readers MUST require exactly 64 raw bytes and MUST NOT accept the v2 envelope.

Manifest v4 changes only the manifest/signature protocol. Its `content_hash` continues to use store content-hash v3, so adding signature discrimination does not create a new store identity.

**Key file formats** remain unchanged and continue to use the versioned `MEREKEY` envelope described in the format table. Signature-protocol versioning does not alter key identity or encoding.

The manifest carries package identity and content identity. Its signature authenticates those exact bytes under a protocol-specific domain without placing signer identity inside the package; trust remains anchored in locally configured fingerprints.

---

## Profile and Generation System

### 6. Profile Manifest Schema

Every generation, `/mere/profiles/<profile>/gen-<N>/profile.kdl`, uses the same manifest schema, whichever profile it belongs to.

The profile manifest uses KDL format, consistent with the recipe format used
throughout Mere. It serves as both the **authoritative record** of a realized
generation and as a **declarative input** for constructing new generations.

One file can serve both roles because each package entry keeps two kinds of
fact in separate fields:

- **Intent**: what was asked for. `requested` says whether the package was
  asked for or is present only as a dependency, and `constraint` says which
  versions are acceptable. An entry asked for with no constraint means "the
  newest available".
- **State**: what was selected. `version`, `release` and `content-hash` name
  the exact artifact.

An entry that has a `content-hash` is **locked**: its state is fixed. A file
whose entries are all locked is a lock in the usual sense, and it still says
what was asked for, so it can be resolved again without losing that. Neither
kind of fact is ever inferred from the other: resolving fills in state and
leaves intent as it was, and a selected version never becomes a constraint.

#### Bidirectional usage

The same `profile.kdl` format flows in both directions — from user to system
and from system back to user — but the user's file and the generation's file
are separate instances with different lifecycles.

- **User's file**: Lives in a project directory or is passed to
  `mere profile apply`. Owned by the user. Contains package names with optional
  constraints or version pins, and, once locked, their resolved state. The
  system writes to it only when asked to by `mere profile lock` (§15.13).
- **Generation's file**: Lives in the generation directory, managed by the
  system. Contains the full resolved state — versions, releases, content
  hashes — and the intent it was resolved from. Written after resolution. Read
  back by activation, verification, gc, upgrade, and profile projection.

Feeding a generation's `profile.kdl` back as input reproduces the exact
system on the same architecture, because the content hashes drive exact
artifact resolution. Cross-architecture, content hashes will not resolve
(the artifacts are different binaries); the version and release fields
serve as fallback constraints, producing the same versions built for the
target architecture. This makes the realized output a portable system
specification within an architecture, and a version-pinned specification
across architectures.

Both imperative commands (`mere install X`) and declarative application
(`mere profile apply profile.kdl`) produce the same artifact — a generation
directory with a fully resolved `profile.kdl`.

#### Input resolution gradient

A file is used as input in one of two ways:

- **Reproduce** (the default for `mere profile apply` and `mere shell`): use
  state where the file has it. Each `package` node is resolved according to
  what fields are present:
  1. **content-hash present** (locked) → look in local store; fetch by hash if
     missing. Version/release are labels, used only as a fallback constraint
     on another architecture. Enters the resolver as a hard constraint.
  2. **version (and optionally release) present, no hash** → an exact pin:
     resolve that version (and release) from the repository. The entry's
     intent is the constraint `==version` (or `==version-release`) unless it
     names its own `constraint`.
  3. **constraint present, no version or hash** → resolve the newest version
     that satisfies the constraint.
  4. **name only** → resolve the newest version.
- **Update** (`mere profile lock --update`, and `mere upgrade` for a profile's
  own generation): ignore state and resolve every requested entry from its
  intent, as in cases 2–4.

When a profile mixes locked and unlocked packages, the resolver handles the
full set. Locked packages enter as hard constraints (strongest possible pin).
The resolver checks consistency across all packages and fails early if
constraints conflict.

A file must not contradict itself: an entry's `version` must satisfy its own
`constraint`. In reproduce mode, `mere profile apply` and `mere shell` refuse a
file whose entry does not, naming the entry. For a locked entry the version is
state the constraint has moved past (the constraint was edited after
locking), and `mere profile lock` resolves it again (§15.13). For an entry
pinned by `version` alone, the pin and the constraint are two intents that
disagree, and the user must change one; `mere profile lock` refuses it too.
An entry with a `version` but no `release` satisfies its constraint if any
release of that version does.

Entries with `requested=#false` are dependencies. They are carried so that a
locked file reproduces the whole closure; resolving never treats one as asked
for, and an update drops any dependency that no requested package needs.

#### Schema

**Required top-level properties (output only — ignored on input):**

| Property         | Type    | Description                 |
| ---------------- | ------- | --------------------------- |
| `schema-version` | integer | Schema version, starts at 2 |
| `created-at`     | u64     | Unix epoch seconds          |
| `generation`     | integer | Generation number N within its profile |

`generation` is written in every generation's manifest that Mere builds. A manifest from the single-root named profile layout never carries it, and that stays true after conversion or adoption, by a change or by `mere store clean`, renames a `root/` into a generation, so a profile can hold several such generations; readers MUST accept a generation whose manifest lacks it. Its absence is how such a manifest is recognized (§15.3.1).

**Package node properties:**

Each `package` node's first argument is the package name (string).

| Property       | Kind   | Type    | On input (user-specifiable)                         | On output (system-resolved)              |
| -------------- | ------ | ------- | --------------------------------------------------- | ---------------------------------------- |
| `version`      | state  | string  | Optional exact version pin                          | Always present                           |
| `release`      | state  | integer | Optional exact build pin                            | Always present                           |
| `content-hash` | state  | string  | Optional, 64 hex chars, exact artifact              | Always present, 64 hex chars             |
| `requested`    | intent | boolean | Optional, default `#true`                           | Always present                           |
| `constraint`   | intent | string  | Optional version constraint, requested entries only | Present when the request had a constraint |

On input, all properties are optional. When `content-hash` is present, it
takes precedence — the system fetches the exact artifact by hash, and
`version`/`release` are treated as labels. When only `version` (and
optionally `release`) is present, the resolver selects exactly that version.
When only `constraint` is present, the resolver selects the newest version
that satisfies it. When only the name is present, the resolver picks the
latest version. A `constraint` on an entry with `requested=#false` is
invalid. An entry whose `version` its own `constraint` does not allow is
refused (see the input resolution gradient above).

**Not in the format:**

- **`store-path`**: derived from content-hash + name + version per spec #1.
  The store path is `{store-root}/{content-hash}-{name}-{version}/`.
- **`arch`**: derived from the target system. Cross-arch install is not a
  supported input.

**Optional top-level properties (may be omitted):**

| Property           | Type    | Description                              |
| ------------------ | ------- | ---------------------------------------- |
| `parent-generation`| integer | Previous generation this was built from  |
| `notes`            | string  | Human comment                            |
| `profile-name`     | string  | Profile name (for multi-profile support) |
| `tool-version`     | string  | Version of `mere` that produced it       |

**Emitted example (output — full resolved state):**
```kdl
profile {
    schema-version 2
    generation 42
    parent-generation 41
    created-at 1769880000
    tool-version "0.6.5"
    notes "weekly update"

    package "busybox" version="1.37.0" release=5 \
        content-hash="ab3f...64chars..." requested=#true

    package "llvm-dev" version="1.0-beta" release=1 \
        content-hash="9f2c...64chars..." requested=#true constraint=">=1.0-beta"

    package "zlib" version="1.3.1" release=2 \
        content-hash="4d7e...64chars..." requested=#false
}
```

**Input example (user-authored — minimal):**
```kdl
profile {
    package "llvm-dev"
    package "busybox"
    package "curl"
}
```

**Input example (pinned and constrained):**
```kdl
profile {
    package "llvm-dev" constraint=">=1.0-beta"
    package "busybox" version="1.37.0" release=5
    package "curl"
}
```

Here `llvm-dev` takes the newest version from 1.0-beta on, `busybox` exactly
1.37.0 release 5, and `curl` the newest version.

**Canonical form**: When emitting `profile.kdl`, `mere` MUST write packages in
sorted order by name, use consistent quoting, and omit comments. This ensures
that identical generations produce byte-identical manifests.

**Signing**: Optional in v2.

**Rationale (KDL)**: KDL is the human-readable format used throughout Mere
(recipes, package metadata). Using it for the profile manifest eliminates a
one-off JSON format, keeps the system to two formats (binary for machine trust
and performance, KDL for everything humans read and write), and enables the
bidirectional input/output usage that makes declarative system management
possible without adding a new file or concept.

#### 6.1 Realization Validity

A profile realization directory (a generation, `gen-N/`, or a named profile's single-root `root/`, §15.3.1) is considered **valid** if and only if:
- `profile.kdl` exists
- `profile.kdl` parses successfully
- `schema-version` is supported

**Incomplete Realizations**: Any realization directory lacking a valid manifest **MUST** be treated as:
- Non-existent for all purposes
- Ignored by publishing, activation, GC, listing, and rollback commands

**Failure Semantics**: If realization construction fails:
- Partial directories MAY remain on disk
- Tools MUST NOT attempt recovery
- The absence of a valid `profile.kdl` is the sole indicator of failure

**Normative invariant**: The filesystem is the source of truth; the manifest is the authority. No additional state or marker files are permitted.

#### 6.2 Trust Boundary for Profile Metadata

Profile manifests are **unsigned** in v1. The system assumes:
- `/mere/profiles/system/` is host-owned and trusted for system activation
- Named profile manifests are user-owned and authoritative only for that named profile
- Local filesystem integrity is a prerequisite for correct operation

**GC Implications**: GC correctness depends on system generation manifests and named profile manifests being truthful within their respective trust domains.

**Normative invariant**: If `/mere/profiles/system/` is compromised, system integrity is already lost. If a named profile is compromised, that profile's realization and retention behavior are undefined, but this MUST NOT expand to privileged system activation decisions.

---

### 7. Symlink Validation Boundaries

**a) Allowed symlink targets**:
For profile activation symlinks, the only allowed targets are **inside `/mere/store/`** (specifically: inside a store root like `/mere/store/<hash>-<name>-<version>/...`). Nothing in `/etc`, `/run`, `/tmp`, `/home`, etc. If it's not in the store, it's not a valid activation target.

**b) Allowed symlink destinations**:
Activation may create symlinks **only inside the profile realization directory being built**, `/mere/profiles/<profile>/gen-<N>.staging/...`. Never write outside that tree during build. The only exceptions are the control pointer used to publish the finished realization, the profile's `current`, and in a named profile the writes §15.3.1 specifies: the `root` compatibility link and the renames of conversion and adoption.

**c) Relative symlinks inside packages**:
Yes, relative symlinks in store payloads are allowed **if they resolve safely**. Absolute symlinks are allowed only if they resolve within the same store root (rare; usually reject them as escape hatches).

**d) Symlink chain validation**:
Validate symlinks as **a chain**, not single-hop. Rules:
- Resolve symlink chains with controlled traversal:
  - **Max depth: 64** (hard limit, covers all reasonable cases)
  - Loop detection (track visited paths)
  - Path traversal (`..`) rejection if it would escape the boundary
- Boundary depends on context:
  - Store-internal links: boundary is the **store root** of that package
  - Profile links: target must stay in **store**, destination must stay in **profile root**

**Resolution algorithm** (controlled traversal with boundary checking):
1. Read symlink target via `readlink()`
2. If target is relative, resolve against symlink's parent directory
3. Normalize path (collapse `.`, `..`, redundant slashes)
4. Check boundary at each step - reject if path escapes allowed root
5. If result is still a symlink, repeat from step 1 (increment depth counter)
6. Stop when target is not a symlink, or depth exceeded, or loop detected

**e) Internal package symlinks** (e.g., `libfoo.so -> libfoo.so.1`):
Allowed and expected. Treated as normal store payload. Requirement: when resolved, must not escape the package's store root. Chains like `libfoo.so -> libfoo.so.1 -> libfoo.so.1.2` are fine. A symlink like `libfoo.so -> /usr/lib/libfoo.so.1` is rejected (points outside store).

**Two validators**:

1. **Store payload validator** (at package creation and store ingestion):
   - Runs when the payload is materialized as a filesystem tree:
     - At package creation time (`mere dev build`) - validates staged directory before archiving
     - At store ingestion/install time (`mere install`) - validates extracted package before moving to store
   - Does NOT run at `mere dev import` - which is metadata-focused and doesn't fully extract payloads
   - Walk all symlinks inside the payload root
   - Ensure each symlink's resolved target stays within that same root
   - Reject links that escape, loop, or exceed depth

2. **Profile realization validator** (during realization build):
   - Every symlink created in profile must:
     - Have destination path within the profile root
     - Target a path within `/mere/store/` (ideally within store roots listed in generation manifest)

---

### 8. Atomic Switching Mechanics

**Symlink structure**:
```
/usr/bin -> /mere/profiles/system/current/usr/bin
/mere/profiles/system/current -> gen-<N>
```

Every profile switches the same way; the system profile is the one whose `current` the host's `/usr` reaches.

**Switching procedure** (in `/mere/profiles/<profile>/`):
1. Validate the target generation:
   - Generation directory exists
   - `profile.kdl` exists and parses (completion marker)
   - Schema version is sane
2. Clean up any stale temp symlink (idempotent): `unlink(".current-new")` ignoring ENOENT
3. Create temporary symlink: `.current-new -> gen-<N>`
4. Atomic rename: `rename(".current-new", "current")`

**Validation philosophy**: The manifest serves as a **completion marker** - its presence and parseability indicates "this generation was assembled coherently." Activation performs **fast integrity checks** (store paths exist, are within `/mere/store`, and are root-owned/read-only for the system profile). For system profile activation, content hash verification is **mandatory for unhardened store objects** — the content hash is recomputed and compared against the manifest before hardening. Already-hardened objects (root-owned with immutable flags) skip verification since they were verified when first admitted. This ensures correctness without redundant work on subsequent installs. For named (non-system) profiles, full hash verification remains opt-in due to cost.

**Idempotent cleanup**: If `.current-new` exists from a previously interrupted switch, it is deleted unconditionally before creating a new one. This makes switching idempotent and self-healing.

**Concurrency**: The atomic rename keeps every reader's view valid: the system is always in a valid state. Switching any profile's `current` still takes the per-root store lock, like every mutation, so it cannot interleave with `mere store clean` deciding which generations to keep.

**How many symlinks change**: Exactly **one** (the profile's `current`). The `/usr` subtree symlinks (`/usr/bin`, `/usr/lib`, etc.) never change after initial setup.

**Running processes**: Not migrated. Old processes continue seeing old paths (via their already-opened file descriptors and cached paths). New processes see the new profile. Process restarts are policy/service-management concerns, not handled by the switch itself.

**Rollback**: Same procedure in reverse - atomically update the profile's `current` to point back to `gen-<N>` (or any previous generation that still exists). This holds for every profile.

---

### 9. Path Hierarchy and Configuration

Mere uses a single system-wide root at `/mere/` (or `${root}/mere/` for alternate roots). User-specific data is minimal.

#### 9.0.1 System Paths (`/mere/`)

```
/mere/
├── config.kdl              # System-wide configuration (remote repos, global settings)
├── store/                  # Content-addressed package storage (mode 1777, sticky bit)
│   ├── .incoming/          # Temporary staging for atomic admission
│   └── <hash>-<name>-<version>/
│       ├── manifest.v1     # Package manifest (excluded from content hash)
│       ├── manifest.v1.sig # Manifest signature (excluded from content hash)
│       └── ...             # Package payload
├── profiles/               # Generations of every profile
│   ├── system/             # System profile (root-owned)
│   │   ├── current -> gen-N
│   │   └── gen-N/
│   └── <user>/             # User profiles, same layout
│       ├── current -> gen-N
│       └── gen-N/
│           └── profile.kdl
├── dev/                    # Local development state (mode 1777 subdirs)
│   ├── repo/
│   │   └── <name>/
│   │       ├── refs/
│   │       │   └── current -> ../gens/gen-<N>/
│   │       ├── gens/
│   │       │   └── gen-<N>/
│   │       │       ├── <name>.db
│   │       │       └── <name>.db.sig
│   ├── build/
│   │   └── <name>-<version>-<release>-<uuid>/
│   │       ├── build-src/        # MERE_BUILD_DIR - source unpack + phase working directory
│   │       ├── sources/          # MERE_SOURCES_DIR - downloaded/copied source artifacts (optional)
│   │       ├── dest/             # MERE_DESTDIR / DESTDIR - install destination root
│   │       ├── profile/          # Build dependency environment (symlinks into store)
│   │       ├── build.log
│   │       └── build-report.kdl
│   ├── outputs/            # Latest built package archives by recipe tuple
│   └── cache/
│       ├── sources/        # Shared source artifact cache for local builds
│       └── build/          # Shared build execution cache for local builds
├── cache/                  # Downloaded artifacts (can be purged)
│   ├── packages/           # Shared package archive pool (canonical archive_hash filenames, GC-managed)
│   └── repos/
│       └── <name>-<hash16>/   # Trust-context-scoped cache directory
│           ├── <name>.db
│           ├── last_sync.kdl
├── gc-roots/               # GC root symlinks (admin-controlled, NOT world-writable)
│   ├── profiles/
│   │   ├── system/
│   │   │   ├── current -> /mere/profiles/system/current
│   │   │   └── kept/
│   │   │       └── gen-N -> /mere/profiles/system/gen-N
│   └── pins/
│       └── <pin-name> -> /mere/store/<hash>-<name>-<version>/
└── keys/                   # System-wide public keys (optional)
```

#### 9.0.2 User Paths (`~/.mere/`)

```
~/.mere/
├── keys/                   # User's personal signing keys (secrets)
└── trusted.kdl             # Fingerprints this user trusts
```


**Directory Permissions**:

| Directory             | Owner     | Mode | Rationale                                                                   |
| --------------------- | --------- | ---- | --------------------------------------------------------------------------- |
| `/mere/store/`        | root:root | 1777 | **Required**: Allows unprivileged admission, prevents unauthorized deletion |
| `/mere/dev/repo/`   | root:root | 1777 | **Required**: Multi-user local repo authoring without conflicts              |
| `/mere/dev/build/`  | root:root | 1777 | **Required**: Multi-user build workspaces, prevents workspace deletion       |
| `/mere/dev/outputs/` | root:root | 1777 | Latest exported build outputs by recipe tuple                               |
| `/mere/dev/cache/`  | root:root | 1777 | Shared developer cache root for build workflow state                         |
| `/mere/dev/cache/sources/` | root:root | 1777 | Shared local source cache for development builds                     |
| `/mere/dev/cache/build/` | root:root | 1777 | Shared build execution cache for development builds                  |
| `/mere/gc-roots/`     | root:root | 0755 | **Required**: Admin-controlled GC keep-set, NOT world-writable              |
| `/mere/cache/`        | root:root | 1777 | Shared cache root, safe concurrent use                                       |
| `/mere/cache/packages/` | root:root | 1777 | Shared package archive pool for local reuse; `mere store clean` prunes unreferenced archives |
| `/mere/cache/repos/`  | root:root | 1777 | Remote repository sync cache                                                  |

**Build Workspace Structure**:

The `${root}/mere/dev/build/<name>-<version>-<release>-<uuid>/` directory is the canonical host-visible build workspace:
- **Primary debugging artifact** for build inspection
- **Workspace naming**: `<name>-<version>-<release>-<uuid>` where `<name>`, `<version>`, `<release>` come from the recipe and `<uuid>` is a random hex string for uniqueness
- **Lifecycle**: Preserved by default on both success and failure until explicit cleanup
- **Minimum structure**: `build-src/` (working tree), `sources/` (downloads, optional), `dest/` (staging root), `profile/` (build dependency environment), `build.log`, and `build-report.kdl`

The build profile (`profile/`) contains the realized build dependency environment (symlinks into the store). It is ephemeral, created fresh for each build, and lives inside the preserved workspace.

#### 9.0.3 Access Model

| Path                     | Owner | Write Access                          | Purpose                                                    |
| ------------------------ | ----- | ------------------------------------- | ---------------------------------------------------------- |
| `/mere/config.kdl`       | root  | root only                             | Remote repos, global settings                              |
| `/mere/dev/repo/`         | root  | anyone can create subdirs             | Local repo sources (authoritative, mutated by mere import) |
| `/mere/dev/build/`        | root  | anyone can create subdirs             | Build workspaces                                           |
| `/mere/dev/outputs/`      | root  | anyone can create subdirs             | Exported build outputs                                     |
| `/mere/dev/cache/`        | root  | anyone can create subdirs             | Development cache root                                     |
| `/mere/dev/cache/sources/`| root  | anyone can create subdirs             | Shared local source cache for builds                       |
| `/mere/dev/cache/build/`  | root  | anyone can create subdirs             | Shared build execution cache for builds                    |
| `/mere/store/`            | root  | anyone can add (append-only protocol) | Package content                                            |
| `/mere/store/.incoming/`  | root  | anyone                                | Temporary staging                                          |
| `/mere/profiles/system/` | root  | root only                             | System profile                                             |
| `/mere/profiles/<user>/` | user  | user                                  | User profiles                                              |
| `~/.mere/keys/`          | user  | user                                  | Personal signing keys                                      |
| `~/.mere/trusted.kdl`    | user  | user                                  | Personal trust config                                      |

---

### 9.1 Configuration Files

#### config.kdl (`/mere/config.kdl`)

System-wide configuration defining remote repositories and global settings:

```kdl
// Remote repository definitions
settings {
    // Remote repo sync defaults (seconds)
    sync-ttl 900
    sync-timeout 30
    color false
}

repo "core" {
    url "https://repo.mere.linux/core"
    priority 100
    // Optional overrides (seconds)
    sync-ttl 900
    sync-timeout 30
    // Trusted fingerprints for THIS repo's DB signature
    trusted-fingerprints "abc123...64chars..."  // Official Mere key
}

repo "community" {
    url "https://repo.mere.linux/community"
    priority 200
    trusted-fingerprints "def456...64chars..."
}
```

**Remote repos require trusted fingerprints**: Each remote repo definition MUST include at least one trusted fingerprint. If verification fails or no fingerprints are configured, it is an error.
**Sync TTL and timeout apply only to remote repos**. Local dev repositories are not subject to TTL/timeout settings.

#### trusted.kdl (`~/.mere/trusted.kdl`)

Per-user list of trusted signing key fingerprints **for local repos**:

```kdl
// Fingerprints I trust for LOCAL repository database signatures
// (repos auto-discovered from /mere/dev/repo/)
trusted-fingerprint "abc123...64chars..."  // Official Mere key
trusted-fingerprint "def456...64chars..."  // Bob's key (coworker)
```

**Semantics**:
- Applies to auto-discovered local repos in `/mere/dev/repo/`
- If a local repo's signing key isn't in the user's trusted.kdl, the repo is skipped

**Empty trusted.kdl**: If the file is missing or empty, no local repositories are trusted (they are skipped).

**Damaged trusted.kdl**: If the file cannot be read or is not valid KDL, none of its keys are trusted, and mere warns with the file and the reason. An entry that is not a `trusted-fingerprint` with 64 hexadecimal digits is ignored with a warning, and the other entries still count. The command goes on either way.

---

### 9.2 Key Resolution and Security

Keys are stored in `~/.mere/keys/` (user signing keys) and `/mere/keys/` (system-wide public keys).

**Key matching**: By **fingerprint**, not by repo name or filename. Fingerprint is the BLAKE3 hash of the public key bytes (32 bytes → 64 hex chars).

**Trust model** (two distinct paths):

| Repo Type                   | Trust Source                             | On Verification Failure                           |
| --------------------------- | ---------------------------------------- | ------------------------------------------------- |
| Remote (config.kdl)         | `trusted-fingerprints` in repo definition | **Hard error** - admin configured it, must verify |
| Local (/mere/dev/repo/) | User's `~/.mere/trusted.kdl`             | **Skip repo** - user hasn't opted in              |

**Key lookup procedure**:
1. Load all `.pub` files from `/mere/keys/` and `~/.mere/keys/`
2. Compute fingerprint for each loaded key
3. For verification, find a key whose fingerprint matches the trust source (config.kdl or trusted.kdl)
4. Verify the signature against that key

**No shadowing problem**: Since matching is by fingerprint (cryptographic identity), user keys cannot "shadow" system keys. A key either matches the fingerprint or it doesn't.

**Key file naming**: Filenames are labels only (e.g., `mere-official.pub`). Tools MUST NOT infer trust or identity from filenames.

---

### 9.3 Repository Sources vs Repository Cache

Mere separates authoritative artifacts from synced copies:

**Shared package pool** (local canonical package archive store):
- Lives at `/mere/cache/packages/`
- Canonical filename: `<name>-<version>-<release>-<arch>-<archive_hash>.pkg.tar.zst`
- Used by local authoring, publish staging, and remote sync ingestion to avoid duplicate archive copies
- Repository DB entries bind to packages via `(name, version, release, arch, content_hash, archive_hash)`
- `mere store clean` prunes archives not referenced by any local repo `current/repo.db` or `previous/repo.db`

**Repository cache** (synced, derived — remote repos only):
- Lives at `/mere/cache/repos/<name>-<hash16>/` where `<hash16>` is the first 16 hex characters of a BLAKE3 hash derived from the repo's trust context
- Cache identity hash derivation: sort trusted fingerprints lexicographically, concatenate them, append `"\0"` and the repo name (`sorted_fp1 || sorted_fp2 || ... || "\0" || name`), compute BLAKE3, take first 16 hex characters
- Different trust configurations (same name, different fingerprints) produce isolated cache directories
- Populated by syncing from remote repository URLs defined in `config.kdl`
- Read-only from user perspective; managed by repocache
- **Who refreshes it**: only the owner of `<root>/mere` (root, on a system install) refreshes the shared cache. Any other user refreshes into a cache of their own, `~/.cache/mere/roots/<root-key>/repos/<name>-<hash16>/`, where `<root-key>` is the first 16 hex characters of BLAKE3 of the normalized root path, so trees selected with `--root` stay apart. Whoever publishes into a shared location decides what every reader of it sees, so no user publishes for another
- The owner creates each repository's shared directory with mode 0755, so no one else can add to it. Older releases asked for 1777, which the usual umask of 022 turned into 1755: such a directory, owned by the root's owner, is trusted as it is. One left writable by others (1777 under a zero umask) keeps its mode, since making it private in place would drop the sticky protections over whatever others left in it; readers do not trust it, and removing it lets the owner make it again. Root never uses a per-user cache, even with a preserved `HOME`
- A user who does not own the root reads the shared cache only when the owner of `<root>/mere` also owns its directory, its `last_sync.kdl` and its `current` pointer, and no one else can write the directory. When that copy is within the sync interval, the user uses it and downloads nothing. Otherwise the user refreshes their own cache; when that fails (or with `--no-sync`), they read whichever of the two copies recorded the later sync, and if it does not verify, the other. Both copies are signature-verified before use either way
- When the user has no home directory (`HOME` unset, empty or relative), the shared cache is used as before: read it, fall back to it, but refresh it only if the filesystem allows
- Tracks last successful sync time in `last_sync.kdl`
- On first sync, any old-format directory (`/mere/cache/repos/<name>/`) is deleted automatically (non-fatal on failure)
- **Not used for local package storage**: local package archives are stored in `/mere/cache/packages/`, not per-repo cache directories

**Repository source** (local, authoritative, mutated by `mere import`):
- Lives at `/mere/dev/repo/<name>/`
- Auto-discovered: any valid repo structure under `/mere/dev/repo/` is usable
- No config entry needed - presence is sufficient
- Accessed directly by `RepoCache` — the `cache_dir` points at the source directory itself, avoiding data duplication and stale cache issues
- Signature is verified once on first access; subsequent operations use the already-opened database without re-verification

**Distinction**: A repository source is local because it's a directory you mutate (import writes DB/signature state). A configured remote repo is a URL you sync into cache.

---

### 9.4 Repository Source Layout

A repository source named `<name>` uses a generation-based layout:

```
/mere/dev/repo/<name>/
├── refs/
│   └── current -> ../gens/gen-<N>/     # Active generation pointer
├── gens/
│   ├── gen-1/
│   │   ├── <name>.db                   # SQLite database
│   │   └── <name>.db.sig               # Repository database signature
│   └── gen-2/...
```

**Validation**: A directory is a valid repository source if:
1. `current` symlink exists and resolves to a valid `gens/gen-<N>/` directory
2. `<name>.db` exists within the active generation and is a valid SQLite database
3. `<name>.db.sig` exists within the active generation
4. Signature verifies against a key the user trusts (otherwise repo is skipped)

**Generation rules**:
- `current` symlink MUST be the active repository state used by resolver/install
- Each `gens/gen-N/` MUST be self-contained (`.db`, `.db.sig`)
- Generation activation MUST be an atomic pointer update (temp symlink + rename)
- Repositories without `current` symlink are skipped during local repo discovery

---

### 9.5 Repository Resolution

When resolving repositories for operations:

1. **Remote repos**: Load from `config.kdl`, sync to cache
2. **Local repos**: Auto-discover from `/mere/dev/repo/*/`
3. **Naming conflicts**: If a local repo name matches a remote repo name, **error**. User must rename one.
4. **Trust filtering**: Repos whose DB signature doesn't verify against user's `trusted.kdl` are **skipped** (with debug message)

**Priority**: Remote repos use configured priority. Local repos use default priority.

**Sync policy (remote repos)**:
- `mere install` syncs each remote repo **only if stale** (based on `last_sync.kdl`)
- Default TTL is **15 minutes**
- `--sync` forces a sync regardless of TTL
- `last_sync.kdl` format:
  ```
  sync at=<unix-seconds>
  ```
- On sync failure:
  - If a previously verified cache exists (DB + sig present and `last_sync.kdl` exists), **fall back to cached DB** with a warning/info message

**Sync policy (local repos)**:
- No download or file copying — the source directory is used directly
- Signature is verified at discovery time (`discoverLocalRepos`); the sync step is a no-op
- No `last_sync.kdl` is written
- No TTL or timeout applies
- No old-format cache migration applies

---

### 9.6 Repository Resolution for `mere import`

`mere import <name> <pkg>` resolves the repository source directory:

1. If a repo source exists at `/mere/dev/repo/<name>/`, use it
2. Else if a signing key can be resolved (from `--key` or default `~/.mere/keys/mere.key`), bootstrap a new repository (see 9.8)
3. Else: error "Repository '<name>' not found and no signing key available to bootstrap"

**Normative rule**: `mere import` MUST NOT accept a raw filesystem path to a SQLite database. Repository names map to directories via the standard layout.

---

### 9.7 `mere import` Behavior

`mere import <repo-name> <package-file> [--key <path>]`

1. Resolve `<repo-name>` to directory (per 9.6)
2. Extract manifest from package, validate format
3. Verify package manifest signature against trusted keys available on the authoring machine (hard error on failure)
4. Verify content hash matches package contents (integrity check)
5. Copy package to `/mere/cache/packages/` using canonical filename
6. Add package metadata to `<name>.db`
7. Sign `<name>.db` → `<name>.db.sig` using `--key` or default signing key

**Signature verification is required at import time.** This acts as an authoring quality gate to ensure repository contents are publish-ready.

---

### 9.8 Repository Bootstrap

If a repository source does **not exist** and a signing key can be resolved:

- Create the generation-layout skeleton at `/mere/dev/repo/<name>/`:
  - `refs/` directory with `current` symlink pointing to `../gens/gen-1/`
  - `gens/gen-1/` directory
- Create empty `<name>.db` with schema in `gens/gen-1/`
- Proceed with import
- Sign `<name>.db` with the resolved key
- If any step fails, clean up the partially-created directory

**Key resolution order**:
1. `--key <path>` if provided
2. Default user key at `~/.mere/keys/mere.key`

**Without a resolvable key**: Error "Repository '<name>' not found and no signing key available to bootstrap (checked --key and ~/.mere/keys/mere.key)"

---

### 9.9 Release Publication Requirements

Local repository authoring and public release publication are distinct phases:

- `/mere/dev/repo/<name>/` is for local iteration and testing.
- Local package archives are sourced from `/mere/cache/packages/`.
- Public release output is the externally consumed `{repo}.db`, `{repo}.db.sig`, and `packages/` set.

Normative publication requirements:

1. Publication MUST build the output DB from the dev repo (`/mere/dev/repo/<name>/`) as the sole source of truth. The output directory is a write-only target; it is never read as input.
2. Publication MUST select packages from the dev repo (all latest by default, or explicit selectors) and apply keep-count retention (default N=3 per `(name, arch)`).
3. All selected package archives MUST exist in the local shared pool (`/mere/cache/packages/`). Publication MUST fail if any required archive is missing.
4. Publication MUST fail if repository DB rows and published `packages/` archives do not match by `(name, version, release, arch, content_hash, archive_hash)`.
5. Archive filenames in both `/mere/cache/packages/` and published `packages/` MUST use `<name>-<version>-<release>-<arch>-<archive_hash>.pkg.tar.zst`.

---

### 9.10 Trust Model Summary

| Operation      | Repo Type | Who decides trust | How                                       | On Failure |
| -------------- | --------- | ----------------- | ----------------------------------------- | ---------- |
| Repo sync      | Remote    | Admin             | `trusted-fingerprints` in config.kdl       | Hard error |
| Repo sync      | Local     | User              | `~/.mere/trusted.kdl`                     | Skip repo  |
| `mere import`  | Local     | Importer          | Mandatory manifest signature verification | Hard error |
| `mere install` | Any       | Consumer          | Trusts repo DB (verified at sync time)    | N/A        |

**Producer side**: The repository maintainer controls what goes into their repo. The repo DB signature proves the maintainer published this exact database state.

**Consumer side**:
- **Remote repos**: Admin configures trusted fingerprints in `/mere/config.kdl`
- **Local repos**: Each user configures which signing keys they trust in `~/.mere/trusted.kdl`. Repos signed by untrusted keys are silently skipped

**Package manifest signatures** (inside `.mere/manifest.v1.sig`) provide an additional layer proving who built the package. Verification is mandatory during install/store admission.

---

## Dependency Resolution

### 10. Dependency Resolution Algorithm

**Strategy**: Deterministic greedy resolver with limited backtracking.

**Provider selection order** (first matching wins):
1. **Pins** - explicit system pins override everything (admin-controlled)
2. **Highest version** - using vercmp algorithm (spec #3)
3. **Highest release** - tie-breaker within same version
4. **Repo priority** - lower priority number wins (as configured)

**Backtracking**: Limited backtracking within a requirement's candidate list when conflicts arise. Not a full SAT solver - if greedy + backtracking fails, report error.

**Cycle handling**: Tolerate dependency cycles via **SCC (Strongly Connected Component) condensation**. Treat each SCC as a unit for ordering purposes. Cycles are not errors - they're installed together.

**Conflict handling**: **Hard errors** unless explicit policy/pins select a resolution.
- Path conflicts (two packages own same path): error - detected during profile building
- Provision ambiguity (multiple packages could satisfy a requirement without deterministic selection): error - detected during resolution
- Incompatible version constraints: error

**Normative distinction**:
- Multiple packages CAN provide the same `(type, resource)` in the repository
- Provision ambiguity only occurs during resolution when:
  1. A dependency requires a provision
  2. Multiple packages in the candidate set could satisfy it
  3. The selection rules (pins → version → release → repo priority) don't produce a unique winner

**No silent conflict solving**. User must explicitly resolve via pins or policy.

**Output**: A deterministic installation order (topological sort of condensed dependency graph).

#### 10.1 Resolution Failure Diagnostics

When dependency resolution fails, implementations MUST provide diagnostics that include:
- The failing requirement
- All candidate providers considered
- The rule that rejected each candidate (version, release, pin, priority, conflict)

**Backtracking Exhaustion**: If limited backtracking fails:
- The resolver MUST report the minimal conflicting set
- Silent fallback or heuristic resolution is prohibited

**Normative invariant**: Resolution errors must be actionable without guesswork. This aligns with Mere's prohibition on silent conflict solving.

---

### 11. Repository Priority vs Version

**Rule**: Version wins by default. Repository priority is a tie-breaker, not a "prefer older stable even if newer exists elsewhere" mechanism.

**Selection order** (confirming spec #10):
1. Pins (explicit override)
2. Highest version (vercmp)
3. Highest release
4. Repo priority (tie-breaker only)

**Example**: If `core` repo (priority 10) has `foo-1.0` and `community` repo (priority 50) has `foo-1.1`, the resolver picks `foo-1.1` from `community` because version wins.

---

## Garbage Collection

### 12. GC Root Storage

GC roots are a combination of:
- **Directory-namespaced symlinks under `/mere/gc-roots/`** for the system profile and explicit pins
- **The kept generations of each named profile**, read directly from `/mere/profiles/<name>/`

**Structure**:
```
/mere/gc-roots/
├── profiles/
│   ├── system/
│   │   ├── current -> /mere/profiles/system/current
│   │   └── kept/
│   │       ├── gen-41 -> /mere/profiles/system/gen-41
│   │       └── gen-42 -> /mere/profiles/system/gen-42
└── pins/
    ├── my-pin -> /mere/store/<hash>-foo-1.0/
    ├── my-pin.note
    └── ...
```

Named profiles are **not** mirrored into `/mere/gc-roots/`, which only root may write, while a named profile belongs to the user who owns its directory. GC computes each named profile's kept set from its own directory instead, by the same retention policy as the system profile.

**Pins**: Named symlinks under `gc-roots/pins/` pointing to store paths. Optionally accompanied by a `.note` file (plain text) explaining why the pin exists.

**What creates/removes roots**:
- **System generation switching**: Creates/maintains roots for active and kept system generations
- **Named profile switching**: Changes only the profile's `current`; its kept set follows from its directory
- **Admin commands**: `mere store pin` / `mere store pin remove` create/remove explicit pins (requires root)
- **Conversion and adoption** of named profiles (§15.3.1), whether by a change or by `mere store clean`: publish or switch the profile's `current`, so its kept set follows from the converted layout
- **GC**: Never mutates roots in `/mere/gc-roots/`, and changes a named profile's roots only by the conversion and adoption above, which keep its active realization; otherwise only deletes store paths unreachable from any root

**Generation retention policy** (the same for every profile, applied to each profile separately):

A generation is "kept" if:
1. It is the profile's **active generation** (`current`), OR
2. It is among the profile's **last K generations** (default K=2, configurable), OR
3. It has an **explicit keep marker** (`/mere/profiles/<profile>/gen-N/.keep` exists)

For the system profile, a kept generation has a root under `/mere/gc-roots/`. For a named profile, being kept is itself what roots it.

**Keep marker files**:
- `/mere/profiles/<profile>/gen-N/.keep` - empty file or small text marking a generation as explicitly kept
- `/mere/profiles/<profile>/gen-N/.keep.note` - optional human explanation (like pin notes)

**Root management during system activation**:
1. Update `gc-roots/profiles/system/current` to point to the active generation
2. For each kept system generation: ensure a root exists under `gc-roots/profiles/system/kept/`
3. For system generations not satisfying kept criteria: remove the root from `kept/`

**Named profile liveness**:
- Each valid generation in a named profile's kept set is a root
- No GC-root symlink is created for named profiles
- Deleting the profile directory removes its roots

**Generation deletion** (`mere store generation delete [-p <profile>] <N>`):
- Removes the generation directory (`/mere/profiles/<profile>/gen-N/`)
- Removes the corresponding root under `/mere/gc-roots/` if it exists
- Fails if trying to delete the active generation, or a named profile's active realization however §15.3.1 found it

**Explicit keep/unkeep commands**:
- `mere store generation keep [-p <profile>] <N>` - creates `.keep` marker on a generation
- `mere store generation unkeep [-p <profile>] <N>` - removes `.keep` marker (the generation may still be kept by the retention window)

**GC algorithm (MVP)**:

GC is filesystem-driven and does not perform transitive dependency closure at GC time. A generation is already the realized closure of what's needed. GC keeps exactly what kept generations and explicit pins reference.

Algorithm:
1. **Collect reachable set**:
   - Walk all symlinks in `/mere/gc-roots/` recursively
   - For system generation roots (under `profiles/system/`):
     - Follow symlink to generation directory
     - Read generation manifest
     - Derive store path from each package entry (content-hash + name + version)
     - Add each to reachable set
   - For pin roots (under `pins/`):
     - Add store path to reachable set directly
   - For each named profile under `/mere/profiles/` (§15.3.1):
     - A broken profile: every valid generation is a root
     - A profile that cannot be read safely: reported, and contributes no roots
     - Otherwise, determine its kept set by the retention policy
     - For each valid generation in it, read the generation manifest
     - Derive store path from each package entry (content-hash + name + version)
     - Add each to reachable set
     - A named profile not yet converted (§15.3.1) is rooted by its active realization, read from that realization's manifest, and by every other valid generation it holds, since step 4 converts it before applying retention
     - A real `root/` directory beside `current`, awaiting adoption (§15.3.1), is also a root, read from its manifest, so step 3 keeps what step 4 adopts, and so is the generation an `.adopting` link names

2. **Enumerate candidates**:
   - Scan `/mere/store/` directory
   - Each direct child directory is a candidate store object
   - `.incoming/` is not a store object and is not a deletion candidate here; it is swept separately in step 5
   - Don't parse name/version from path; use exact path for reachability

3. **Delete unreachable**:
   - For each candidate not in reachable set:
     - Verify path is exactly a direct child of `/mere/store/`
     - Verify path is a directory (not symlink or file)
     - Clear filesystem immutable flags (`FS_IMMUTABLE_FL`) recursively on all files and directories before deletion
     - Delete recursively

4. **Prune unkept generations**, for every profile, without following symbolic links inside named profile directories (§15.3.1):
   - Convert single-root named profiles, and finish or perform adoption of a `root/` directory beside `current`, first (§15.3.1), so pruning sees their `current`
   - Enumerate `gen-N/` directories under `/mere/profiles/<profile>/`
   - Determine the kept set using the retention policy (`current`, last K, `.keep`), adding a named profile's active realization (§15.3.1) whatever rule found it
   - Delete any generation directory not in the kept set
   - Do not prune a broken profile, whose generations step 1 all rooted, so fixing its `current` loses nothing, nor a profile that cannot be read safely
   - Remove leftovers of interrupted work: `gen-<N>.staging` directories and `.current-new` links in every profile, and in named profiles `.root-new-<nonce>/` directories; then create a missing `root` compatibility link (§15.3.1)

5. **Reclaim abandoned store staging**:
   - Sweep `/mere/store/.incoming/` under the scratch ownership protocol (§4.3)
   - Live staging directories (owner lock held) are left untouched
   - Reclaimed directories are reported alongside deleted store paths

Generation pruning is therefore decoupled from activation: switches change which generations are kept, and `mere store clean` is the operation that reclaims unkept generations on disk.

**Safety measures**:
- Refuse to run GC if `/mere/gc-roots/` has no roots
- Only delete direct children of `/mere/store/` that are directories
- Don't follow symlinks when scanning the store
- Take exclusive lock (same as switching) to prevent races with installs/activation

**CLI**:
- `mere store clean` - run garbage collection (store objects + unkept generations of every profile)
- `mere store clean --dry-run` - show what would be deleted (paths + count) without deleting

**Dry-run output**:
```
Would delete:
  /mere/store/abc123...-oldpkg-1.0/
  /mere/store/def456...-unused-2.0/
  /mere/profiles/system/gen-3/
Summary: would delete 3 paths
```

**Safety**: GC never deletes a store path that is reachable from any root. Roots are the single source of truth for "what to keep".

---

## Configuration Management

### 13. Config Template System

**Template location**: `${store_root}/etc-defaults/**` maps to `/etc/**`

Example:
```
/mere/store/<hash>-nginx-1.0/etc-defaults/nginx/nginx.conf
  → /etc/nginx/nginx.conf
```

**When templates are processed**: During generation activation. Template processing is part of the "switch to system-N" flow, not a separate user-invoked step.

**Template scanning**: Walk each package's store root at activation time, looking for `etc-defaults/` subtrees. This follows the "filesystem as truth" pattern—no separate template registry in the manifest.

**Which packages**: All packages in the active generation are scanned. The
idempotent rules (copy if missing, skip if identical, report drift if differs)
make this safe and simple.

**Activation behavior**:
- If destination **missing** → copy the regular file or create the symlink in `/etc`
- If destination **exists and differs** → leave `/etc` unchanged and record the
  drift in activation output
- If destination **exists and identical** → do nothing. Compare symlinks by
  their target text, not by reading their referents.

**Key rule**: Activation **never overwrites** an existing `/etc` entry, including
an administrator's dangling symlink. Activation does not write through symlinked
parent directories. As with regular defaults, a deleted link is created again on
later activation if its package is still in the system profile. Removing the
package stops that seeding; it does not delete existing `/etc` entries.

**Symlink templates**: Use a relative target that stays within the package's
filesystem tree. For example, a package can ship
`/etc/ssl/cert.pem -> ../../usr/share/example/bundle.pem` together with that
bundle. The link is materialized as written, so it follows the active system
profile at the standard path rather than pointing at a particular store object.

**Duplicate template paths**: If two packages in the same generation both provide `etc-defaults/<path>` (same destination), activation MUST fail with an error. No implicit ordering or "last wins" behavior is permitted.

#### 13.1 Template Processing Determinism

**Scan Order**: Packages are scanned for `etc-defaults/**` templates in deterministic order:
1. Sorted by package name (lexicographically)
2. Then by version (vercmp)
3. Then by release

**Collision Errors**: If two packages provide the same destination path:
- Activation MUST fail
- The error MUST list both providers explicitly

**Drift handling**: Activation MUST NOT eagerly materialize `.new` files for
differing paths. Drift is inspected and applied on demand through `mere etc`
commands using the active generation's `etc-defaults/**` trees as the source of
truth.

**Rollback behavior**: `/etc` is host-owned and mutable. Rolling back to a previous generation does not rewind `/etc` state. The rollback changes `/usr` (via profile switching), but `/etc` remains whatever the host currently has. Rolling back may cause activation to report different drift against active defaults, but never overwrites.

**User helpers**:
- `mere etc status` - list differing and missing `/etc` paths relative to the active system generation
- `mere etc diff <path>` - show diff between current `/etc` content and the active generation's default
- `mere etc apply <path>` - install or replace `/etc` with the active generation's default, backing up to `.old` when replacing

**No templating language**: These are literal files or symlinks, not a
language with variables or conditionals.

---

## Build Environment

### 14. Build Environment Details

#### Shell Interpreter
- Phases executed using **POSIX `/bin/sh -e -c "<phase script>"`**
- `-e` causes abort on first failing command
- Recipes must not rely on bash-specific features (POSIX sh only)

#### Workspace Structure
Each build gets a unique workspace:
```
${root}/mere/dev/build/<name>-<version>-<release>-<uuid>/
├── build-src/      # MERE_BUILD_DIR - source unpack + phase working directory
├── sources/  # MERE_SOURCES_DIR - downloaded/copied source artifacts (patches, configs)
├── dest/     # MERE_DESTDIR / DESTDIR - install destination root
└── profile/  # Build dependency environment (symlinks into store)
```

The workspace directory is bind-mounted to `/work` inside the chroot namespace.

#### Working Directory
- Phases start in `MERE_BUILD_DIR` by default
- Recipes may `cd` explicitly if needed

#### Guaranteed Environment Variables

**Paths:**
- `MERE_BUILD_DIR` - build/source working directory for phases
- `MERE_SOURCES_DIR` - downloaded/copied source artifacts (patches, configs)
- `MERE_DESTDIR` - install destination root

**Build compatibility:**
- `DESTDIR=${MERE_DESTDIR}`
- `PREFIX=/usr`
- `PATH` explicitly set to minimal toolchain (no host leakage)

#### Multiple Output Packages
- **Build phases** (`prepare`, `build`, `check`) run **once**, shared across all outputs
- **Install phase** runs **once**, installing into `MERE_DESTDIR` / `DESTDIR`
- Output packages are split by each package's `files` patterns against `DESTDIR`
- Packages must not write outside `MERE_DESTDIR` / `DESTDIR`

#### Failure Semantics
- **Any phase failure aborts the entire build**
- Phase fails if shell exits non-zero
- Partial success not allowed (no "one subpackage built, another failed")
- Failures reported via diagnostic context (phase, output package, failing command)

#### 14.0 Build Workspaces and Artifact Reuse

Build execution MUST use a fresh scratch workspace under `${root}/mere/dev/build/<name>-<version>-<release>-<uuid>/`.

That workspace is an execution scratch area, not resumable build state. Reuse MUST come from explicit build artifacts and cache keys, not from resuming a prior mutable session.

The build runner MUST execute phases as **discrete invocations**, not one merged shell script:

1. `prepare` (if present)
2. `build` (if present)
3. `check` (if present)
4. `install` (if present)
5. `package` (split staging + archive creation)

Each phase invocation MUST run as:

- POSIX `/bin/sh -e -c "<phase script>"`

The process environment MUST be re-established for each phase. Shell process state from earlier phases (working shell variables, shell functions, traps, etc.) MUST NOT be relied upon.

**Execution artifact model**:

- Build reuse MUST be represented by explicit cached artifacts, not hidden session checkpoints.
- Cached artifact classes MUST include at least:
  - fetched sources
  - unpacked source tree
  - realized dependency profile tree
  - per-phase outputs for `prepare`, `build`, `check`, and `install`
  - split staging tree
  - package archives
- Re-running the same build request MUST be the mechanism for reuse and recovery. There is no separate resume command.

**Execution backend model**:

- Build execution MUST be represented internally as a coarse node pipeline with explicit node kinds and explicit artifact outputs.
- The minimum node set MUST include:
  - `source_fetch`
  - `source_unpack`
  - `profile_realize`
  - `prepare`
  - `build`
  - `check`
  - `install`
  - `split_stage`
  - `package_archive`
- The build orchestrator MUST NOT be the source of cache protocol truth. Cache key computation, cache restore, and cache store behavior for these node kinds MUST live behind a dedicated execution backend / solver boundary.
- The orchestrator MAY still own miss-path execution details (for example invoking phase scripts or package splitting) so long as the solver boundary remains the authoritative execution-cache interface.

**Solver API model**:

- The execution backend MUST expose typed request/response APIs for cacheable build operations rather than requiring callers to construct ad hoc cache key and artifact plumbing inline at each call site.
- Request construction MAY be step-specific and coarse; the system does not require a generic unrestricted DAG language.
- The current build pipeline MAY remain ordered and mostly linear even when represented through explicit node and solver APIs.

**Artifact identity rules**:

- Final package/store identity MUST remain content-addressed and MUST ignore mtimes.
- Build execution snapshots MUST use a separate identity relation that includes operationally relevant metadata required for correct tool behavior.
- For directory/tree snapshots used by the build cache, that operational metadata MUST include file mtimes and mode bits at minimum.

**Failure and preservation rules**:

- On phase failure, the build MUST fail immediately.
- The scratch workspace MUST be preserved for inspection.
- Failure output MUST identify the preserved workspace path.
- On full success, the scratch workspace MUST remain available for inspection until explicit cleanup.
- Successful build output SHOULD identify the workspace path, build log path, and build report path.

**CLI contract**:

- `mere dev build <recipe>` executes a build in a fresh scratch workspace.
- `mere dev build --no-cache <recipe>` MUST skip build-cache reads for that run while still writing newly produced cache artifacts.
- `mere dev build --no-network <recipe>` MUST run the `prepare`, `build`, `check` and `install` phases of a recipe without network access (§14.1.0), unless the recipe sets `needs-network true`.

**Build outputs and lifecycle**:

- Successful development-build package archives MUST be exported to `${root}/mere/dev/outputs/<name>-<version>-<release>-<arch>/`, where the tuple identifies the source recipe. The per-build subdirectory MUST be wiped and recreated on each build so it always reflects exactly the latest result.
- Development build outputs are not build-cache entries and MUST NOT be deleted by `mere dev clean --cache`.
- `mere dev import <repo>` MAY use `${root}/mere/dev/outputs/` as the default source of locally built package archives, scanning all per-build subdirectories.

**Packaging concurrency**:

- Split analysis and staging MAY remain serial.
- Package archive creation MAY execute in parallel once per-package staged trees are ready.
- Parallel archive execution MUST preserve deterministic result ordering in user-visible build results and reporting.

### 14.1 Build Isolation Model (Mount Namespace + userns + chroot)

All builds execute inside a **mount-namespace-isolated synthetic root** with **bind mounts**, a **user namespace**, and **chroot**. Profile directories and `/mere` are bind-mounted into the synthetic root so that store symlinks resolve correctly.

`mere shell` uses the same namespace mechanism with a different mount policy: host `/home`, `/var`, `/run`, `/dev` are accessible, `/etc` uses overlayfs (with fallback to read-only bind mount), and `/mere` is read-write so `mere install` works from inside.

Shell mode also bind-mounts the host `/sys` read-only, with `nosuid`, `nodev`, and `noexec`, so Mesa/libdrm and other userspace drivers can discover the devices already accessible through `/dev`. This bind is deliberately **non-recursive**: host child mounts such as debugfs, securityfs, and efivarfs are not imported. A read-only remount of a recursive bind would not by itself make those child mounts read-only. Failure to establish the read-only mount fails shell setup; it must not fall back to writable sysfs. Recipe build mode does not expose host sysfs and retains its minimal device policy.

Session directories are created under `$XDG_RUNTIME_DIR/mere-env/<session-id>/`, falling back to `/tmp/mere-env-<uid>/<session-id>/` when `XDG_RUNTIME_DIR` is unset.

The session base directory (`mere-env` / `mere-env-<uid>`) MUST be a directory owned by the invoking user with no group or other access. Mere creates it mode `0700` and, if it already exists, MUST verify ownership and mode before use — refusing to proceed rather than reusing a base that is a symlink, is owned by another user, or is group/world accessible. The base is uid-scoped rather than a single shared name because it lives in a world-writable parent: a shared name belongs to whichever user creates it first, which both locks other users out and lets that user choose where another user's session tree — including the overlayfs upperdir backing `/etc` inside `mere shell` — is stored.

The mounts inside a session tree are private to its mount namespace and disappear when that namespace exits. The **directories do not**: they are reclaimed under the scratch ownership protocol (§4.3), not by namespace teardown.

#### 14.1.0 Phase Network Isolation

With `--no-network`, each `prepare`, `build`, `check` and `install` phase runs in its own network namespace, created after the user namespace. That namespace holds only a loopback interface, which Mere brings up so a phase can still talk to itself. Any other connection fails with `ENETUNREACH`. Source fetching, dependency realization, split staging and package archive creation run outside the phase namespaces and keep their network access. `mere shell` is never network isolated.

A recipe that must download during a phase declares `needs-network true`; the declaration overrides `--no-network` for that recipe. The phase cache key (`phase-step-v2`) records whether network access was denied, so a phase restored from a run that had network access is never replayed for a run that denies it. When a phase fails with network access denied, Mere prints a hint naming `needs-network`.

The flag makes phase network use visible and reviewable. It does not show that what a declared recipe fetches is pinned.

#### 14.1.1 Build Workspace Root

Mere uses `${root}/mere/dev/build/` as the build workspace root directory:

- **Path**: `${root}/mere/dev/build/`
- **Owner**: `root:root`
- **Mode**: `1777` (world-writable with sticky bit)

#### 14.1.2 Workspace Naming

Each build execution allocates a unique workspace directory under `${root}/mere/dev/build/`:

- **Format**: `<name>-<version>-<release>-<uuid>`
- `<name>` is the recipe package name
- `<version>` is the recipe version
- `<release>` is the recipe release number
- `<uuid>` is a random hex string for uniqueness

Resulting path example:

- `${root}/mere/dev/build/nginx-1.24.0-1-a3f2b1c9d4e5f678/`

#### 14.1.3 Build Workspace Layout

Each workspace directory contains the build artifacts directly (no `root/` or `work/` subdirectories):

```
${root}/mere/dev/build/<name>-<version>-<release>-<uuid>/
├── build-src/        # MERE_BUILD_DIR - source unpack + phase working directory
├── sources/          # MERE_SOURCES_DIR - downloaded/copied source artifacts
├── dest/             # MERE_DESTDIR / DESTDIR - install destination root
├── profile/          # Build dependency environment (symlinks into store)
├── tmp/              # TMPDIR - disk-backed scratch for the build
├── build.log
└── build-report.kdl
```

The workspace directory is the canonical host-visible debugging artifact. Mere SHOULD print the workspace path prominently for both successful and failed builds.

#### 14.1.4 Namespace Isolation

Build execution uses the following namespace setup:

1. **User namespace** (`unshare(CLONE_NEWUSER)`) with uid/gid mapping
2. **Mount namespace** (`unshare(CLONE_NEWNS)`) to isolate all mount changes
3. **PID namespace** (`unshare(CLONE_NEWPID)`) so the environment sees only its own processes
4. **Private mounts** (`mount(MS_REC | MS_PRIVATE)` on `/`) to prevent propagation
5. **Fork**, so the child is PID 1 of the new PID namespace and performs all remaining setup
6. **Synthetic root** constructed at a session-specific temporary path
7. **Bind mounts** of profile directories (`bin`, `sbin`, `lib`, `usr`) into the synthetic root (read-only)
8. **Bind mount** of `/mere` into the synthetic root (read-only for builds)
9. **Bind mount** of the workspace directory to `/work` in the synthetic root
10. **Private procfs** mounted at `/proc` inside the synthetic root
11. **Chroot** into the synthetic root

Step 5 is required by step 10, not incidental: `unshare(CLONE_NEWPID)` moves only *children* into the new PID namespace, and mounting procfs requires the mounter to be inside the namespace the procfs will describe. The process that performs the unshare therefore cannot mount it. The forking process reaps its child and exits with the child's status, so callers observe the command's result unchanged.

A build's command runs as PID 1, so it does not receive default-action signals sent from inside the namespace, and its exit tears down anything else still running there.

In `mere shell`, PID 1 is Mere, and the command runs as its child, so Ctrl-C reaches the command with its usual effect. PID 1 reaps orphaned processes and exits with the command, which tears down the rest. The Mere processes that wait for the command ignore `SIGINT`, `SIGQUIT` and `SIGHUP`, and the environment is killed if Mere is. A command ended by a signal is reported as 128 plus the signal number; if that signal was `SIGINT`, Mere ends itself with it too.

#### 14.1.5 Build Mode Mounts

In build mode, the following mounts are applied:

- Workspace → `/work` (bind, read-write)
- tmpfs → `/var` and `/run`
- Generated minimal `/etc` → `/etc` (bind)
- tmpfs → `/dev` with essential device nodes (`null`, `zero`, `random`, `urandom`, `tty`)
- A **private procfs** → `/proc`, mounted `nosuid,nodev,noexec`
- tmpfs → `/tmp`

`/proc` MUST be a procfs mounted for the environment's own PID namespace. It MUST NOT be a bind mount of the host `/proc`, which places the host's entire process table — including other users' and other agents' command lines — inside the environment. If the procfs mount fails, the operation MUST fail; falling back to a host bind mount is prohibited, as it silently reintroduces the exposure.

The host `/etc` is NEVER exposed to build scripts. A minimal `/etc` is generated with basic `passwd`, `group`, `hosts`, and optionally `resolv.conf`.

#### 14.1.6 Working Directory and Environment Variables

Inside the chrooted environment:

- `MERE_BUILD_DIR` MUST be `/work/build-src`
- `MERE_SOURCES_DIR` MUST be `/work/sources`
- `MERE_DESTDIR` MUST be `/work/dest`
- `DESTDIR` MUST be set to `${MERE_DESTDIR}`
- `PREFIX` MUST be set to `/usr`
- `TMPDIR` MUST be `/work/tmp`

`TMPDIR` MUST point inside the workspace rather than being left unset. `/tmp` in the synthetic root is a bounded tmpfs (§14.1.5), so an unset `TMPDIR` sends every default-located temporary file into memory; compiling or linking a large package exhausts it and fails with `ENOSPC`. Routing temporaries to the workspace puts them on the same disk as the rest of the build and keeps them inspectable afterwards, alongside the other host-visible build artifacts.

A recipe MAY override `TMPDIR` through its own environment settings. Tools that ignore `TMPDIR` and hardcode `/tmp` remain subject to the tmpfs limit.

The build runner ensures that `/work` in the chroot resolves to the host-visible workspace directory.

#### 14.1.7 PATH Rules

The build runner MUST set `PATH` to a deterministic value and MUST NOT inherit the host `PATH`.

`PATH` MUST reference only standard paths inside the chrooted build root (e.g., `/usr/bin:/bin`) and must not contain host paths.

---

## Profiles and Generations

### 15. Profile System

A **profile** is a named collection of realized package content presented as a `/usr` tree.

#### 15.1 Profile Model

Profiles live under `/mere/profiles/<profile-name>/`. There are two kinds:

1. **System profile** (`system`) - root-owned, the host's `/usr`
2. **Named user profiles** (e.g., `dev`, `go`, `audio`) - owned by the user who created them, entered with `mere shell`

Both kinds keep the same generational layout and history, and are changed, switched, rolled back and collected the same way. What sets the system profile apart is what it is wired to, not how it is stored (§15.3).

#### 15.2 Profile Generations

Every profile uses the nested generational layout.

**On-disk structure**:
```
/mere/profiles/<profile>/
├── current -> gen-42
├── gen-41/
│   ├── bin/
│   ├── lib/
│   ├── share/
│   └── profile.kdl
├── gen-42/
│   ├── bin/
│   ├── lib/
│   ├── share/
│   └── profile.kdl
└── config.kdl        (optional, profile-local config)
```

**Rules**:
- `current` is a symlink to the active generation
- Generation directories are immutable once created
- Generation numbering is per profile and starts at 1
- Next generation = max existing `gen-N` + 1 (filesystem scan, §19)
- A profile with no generations has nothing installed; a newly created empty profile has none. A named profile with generations but no `current` is read by the rules in §15.3.1
- Every change to a profile builds a new generation and switches `current` to it (§15.11); there is no in-place update

#### 15.3 The System Profile

The system profile differs from named profiles only in what it is wired to:

- The `/usr` symlinks point into `/mere/profiles/system/current` (§20).
- Every store object a system generation references MUST be root-owned and hardened before the generation is built (§4.1).
- Activating a system generation also applies host integration: `/etc` templates (§13), boot artifacts and service reconciliation. Activating a named profile's generation switches its `current` and nothing else.
- Its kept generations are mirrored into `/mere/gc-roots/` (§12); a named profile's are read from its own directory.
- Only root may change it.

A named profile is changed by the user who owns its directory, and that user's generations, keep markers and retention are authoritative only for that profile (§6.2).

#### 15.3.1 Single-Root Named Profiles

Releases before named profiles became generational wrote a named profile as one live tree, `/mere/profiles/<name>/root/`, with no `current` and no history. Mere reads that layout and converts it; it never writes it.

A manifest written for a generation always carries the `generation` property; the manifest of a `root/` never does, since the single-root publisher, `profile create --from` included, built every `root/` manifest without a generation number. That difference is what lets a converted `root/` be recognized after it is renamed.

**Active realization**: Every command that reads a named profile, and GC, finds its active realization by the first rule that applies:
1. `current` exists: the generation it names. Its target is read without following it and MUST be exactly `gen-<digits>`, a real directory in the same profile directory; any other target makes the profile broken, and it is reported rather than read. A `root` beside `current` is ignored by readers: either the compatibility link or a directory awaiting adoption (below).
2. `root/` is a real directory, examined without following it: `root/`. The profile is in the single-root layout. A `root` that is a symbolic link is the compatibility link (below), never a realization, and does not select this rule.
3. A generation whose manifest has no `generation` property exists: that generation, a `root/` renamed by an interrupted conversion. Adoption (below) can leave more than one such generation, but only beside `current`. Rule 3 applies only when that generation is the highest-numbered one, as a conversion leaves it: no generation is built in a profile until its conversion has published `current` (below), so a higher generation means `current` existed and was lost.
4. The profile has exactly one generation: that generation. A first publish interrupted after renaming `gen-<N>.staging` into place and before publishing `current` (§15.11) leaves this, and the generation is complete, since a staging directory is renamed into place only once it is built and synced. A profile whose `current` was lost while naming its only generation reads the same way, correctly.
5. A profile with no generations has nothing installed. A profile with generations that no rule above selects has lost its `current` and is broken.

These rules are final only under the store lock, which GC and every change hold. A reader without the lock can observe a conversion or change midway, so before it reports a profile as broken, or fails because the realization it selected vanished or changed while it read it, it MUST read it again from rule 1 under the store lock. A reader opens the realization it selected and reads relative to that open directory.

A realization found by rule 2 has no generation number, so there is nothing to roll back to until the profile is converted.

**Conversion**: A profile found by rule 2, 3 or 4 is converted without rebuilding it:
1. Rule 2: rename `root/` to `gen-<M>/`, where M is the next generation number (§19), with a rename that fails rather than replace an existing `gen-<M>`. The rename keeps the directory's owner, so the profile still belongs to its user.
2. Publish `current` pointing at that generation, or at the one rule 3 or 4 found, as in §8.
3. Create the compatibility link `root` (below).

The old tree thus becomes an ordinary generation that later generations can be rolled back to. An interruption between steps 1 and 2 leaves a profile found by rule 3 or 4, which every reader still reads correctly and the next conversion completes. An interruption before step 3 leaves a converted profile without the link, which the next change or `mere store clean` creates.

**Adoption**: A conversion never leaves a real `root/` directory beside `current`; only an older release changing a converted profile puts one there (below), and it holds that change. A change or `mere store clean` adopts it without rebuilding it:
1. Record the intent: create the symbolic link `.adopting` whose target is `gen-<M>`, M being the next generation number, and make it durable.
2. Rename `root/` to `gen-<M>/`, as in conversion step 1.
3. Switch `current` to `gen-<M>` as in §8.
4. Remove `.adopting`, then recreate the compatibility link.

The user's change thus becomes the active generation, and the generation `current` named before stays as one to roll back to. A change or clean that finds `.adopting` finishes the adoption before anything else: its target is read without following it and MUST be exactly `gen-<digits>`; if that generation exists it resumes at step 3, else if `root/` is still a real directory it resumes at step 2, and otherwise it removes `.adopting`. A `root/` directory found beside `current` after that is adopted anew. GC roots the generation `.adopting` names, like the active realization, so no interruption loses the change. Until adoption the change does not take effect: readers use `current`, and `mere profile list` and `mere shell` warn that the profile holds a change from an older release awaiting adoption. GC roots the directory until it is adopted (§12).

**Compatibility link**: Every named profile that has `current` also has `root`, a symbolic link whose target is exactly `current`. Conversion creates it, and so does the publication of a profile's first generation. Its only reader is an older release (below): Mere never reads through it, never selects it as a realization, and never follows it. Pointing at `current` rather than at a generation, it never needs updating when `current` moves. A change or `mere store clean` that finds it missing beside `current` creates it, as a new link renamed into place, after adopting any `root/` directory found there (below). A `root` that is a symbolic link with any other target is replaced the same way. The link is removed when the single-root layout stops being accepted.

**When conversion happens**: The next change to a profile found by rule 2, 3 or 4, or holding a `root/` directory beside `current`, converts or adopts first, then makes the change as for any generational profile, so an interrupted change leaves at worst a converted profile whose active realization is unchanged. `mere store clean` converts and adopts in every such profile left, so a profile that is never changed does not stay in the old layout. Clean also creates the compatibility link where it is missing, and removes any `.root-new-<nonce>/` staging directory an interrupted publish by an older release left. `mere store clean --dry-run` reports the conversions it would make and makes none.

**Acting in a user's directory**: A named profile directory can be written by its user, while Mere may act in it as root: `mere store clean` converts and prunes there (§12), and root may read any profile with `--profile <name>`. A change to a profile, which builds and publishes a generation (install, uninstall, apply, `mere profile create --from`) or manages its generations (§15.10), runs only as the user who owns the profile directory. Run as anyone else, root included, it MUST fail before it touches the profile, naming the owner. A change to a profile that has no directory yet creates the directory first and then checks its owner, so it never builds in a directory another user made in the meantime. Any operation that runs as a user other than the profile directory's owner MUST NOT follow symbolic links in the profile's own structure: the profile directory, `current`, `gen-N`, `root` whether directory or link, `.adopting`, staging entries, `profile.kdl`, `.keep` markers, and anything it creates, renames or deletes. A generation's projection is a tree of symlinks into the store by design; entering it is not covered, but deleting it removes those links without following them. The operation opens the profile directory and every directory it reads, renames or deletes within, level by level, without following links, refuses anything that is not a real directory or regular file where one is expected, and acts relative to those open directories, never by path. A command fails on such a profile. `mere store clean` reports it, converts and prunes nothing in it, and takes no roots from it, then goes on with the other profiles. Store objects only that profile referenced may then be collected. That harms only the profile's owner, who alone can make it unreadable, while letting it hold up collection would let any user stop GC for everyone. An entry under `/mere/profiles/` that is not a real directory is not a profile and is skipped with a warning. Anything created there, such as `current` or a new generation, is given the profile directory's owner.

**Older releases**: A release from before this layout finds a named profile only through `root`, and follows it. Through the compatibility link it reads each profile's current generation, so its `mere store clean` keeps the store objects that generation references and its read-only commands work. This matters after the system is rolled back to a generation that carries an older `mere`, including by booting it, when no newer code runs. An older `mere store clean` takes no roots from a profile's other generations, so their store objects may be collected and rolling back to them may then fail; that loses history, never the installed packages. An older release's change to a converted profile swaps a new `root/` directory in place of the link. The older release then roots only that directory, so the generation `current` names is no longer protected from an older `mere store clean`, and rolling back to it may fail. The newer release adopts the directory as the profile's newest generation, so the change is kept. Changing a converted profile with an older release is therefore unsupported, though it loses no change.

Accepting the single-root layout is a read-only format variant (§Format Versions and Compatibility). Dropping it is a release decision, taken once systems can be expected to have run `mere store clean` with a release that converts.

#### 15.4 Bidirectional `profile.kdl`

The `profile.kdl` format (spec #6) serves as both the **realized manifest** inside
generation directories, and as the **declarative input**
for building new profiles. There is no separate "requested set" or lockfile.

**User's file** (input): Lives in a project directory or is passed to
`mere profile apply`. Contains package names with optional constraints or
version pins, and, once locked, their resolved state. The system writes to the
user's file only when asked to by `mere profile lock` (§15.13).

**Generation's file** (output): Lives in the generation directory. Contains
the full resolved state — versions, releases, content
hashes — and the intent it was resolved from (`requested`, `constraint`).
Store paths are not stored; they are derived from content-hash + name +
version per spec #1.

**Bidirectional loop**: A generation's `profile.kdl` is a valid input. When fed
back in on the same architecture, content hashes drive exact artifact
resolution — the system fetches the same artifacts by hash, skipping version
resolution. Cross-architecture, content hashes will not resolve; the system
falls back to version/release constraints, producing the same versions built
for the target architecture.

**Input resolution gradient** (see spec #6 for details):
- `package "vim"` → resolve latest from repo
- `package "vim" version="9.1.0"` → resolve with version constraint
- `package "vim" version="9.1.0" release=1 content-hash="e5f6..."` → exact artifact

**Install/uninstall/upgrade semantics**: `mere install <pkg>` reads the
current generation's `profile.kdl`, takes its requested packages and their
constraints, adds the new package, resolves the full set, and builds a new
generation. `mere uninstall` does the same but removes a requested package.
`mere upgrade` resolves the requested packages again from their intent. The
realized `profile.kdl` is always the source of truth for what is installed and
for what was asked for — no separate bookkeeping file.

**Why a package is installed**: `mere why [-p <profile>] <pkg>` says whether
the package was requested, and for each requested package that needs it, the
shortest chain of dependencies that leads to it. `profile.kdl` does not record
dependencies, so the requested packages are resolved again from cached
repository metadata, never the network, with every installed version held —
the way `mere uninstall` finds a package's dependents. Whether the package is
installed is decided from `profile.kdl` first, without the repositories. When
a repository no longer offers an installed version, the resolver picks another
and the answer describes that version's dependencies; the command warns, and
its `--json` result says so in `matches_installed`. When a repository no
longer offers a requested package at all, or the resolution leaves out the
package asked about, the command fails and says so rather than guess.

**Describing a package**: `mere info [-p <profile>] <pkg>` shows the build of
the package the resolver would choose from the repositories: the newest
version across all of them, then the higher-priority repository's, then one
for this architecture over one for any. It shows its version, the
description, homepage and licenses its build recorded (older builds recorded
none), and what it needs and provides.
It also says whether the package is installed in the profile, as which
version, whether it was requested, and how much space its store object takes:
each file counted once however many hard links name it, symbolic links by
their own size. Repository metadata records no sizes, so a package that is not
installed has none. A default `system` profile that does not exist means
nothing is installed; a profile named with `-p` that does not exist is an
error. A repository that cannot be read is skipped with a warning, and an
installed package is described even when no repository is configured. The
package must be offered or installed, or the command fails with
`package_not_found`, whose message says when some repositories could not be
read rather than claim that none offers the package.

**A profile's history**: `mere history [-p <profile>]` lists the profile's
generations, oldest first, with the active one marked (for the system profile
the one `current` names, for a named profile the one §15.3.1 selects): when
each was made and
how its packages differ from its base, as packages added, removed, changed to
another version or release, or rebuilt with the same version and different
content. The base is the generation it was made from, as its manifest records
it, so a change made after a rollback is compared with the generation rolled
back to; when that generation has been deleted or cannot be read, the base is
the nearest older one that can. The oldest generation shown has no base and is
summarized by its package count. A generation whose manifest cannot be read is
listed with the reason, and a broken profile (§15.3.1) is listed with none
active and why. A named profile still in the single-root layout has no history
until its next change converts it. As with `mere info`, a default `system`
profile that does not exist has an empty history, and a profile named with
`-p` that does not exist is an error.

**Rolling back**: `mere rollback [-p <profile>] [<N>]` activates generation
`N` of the profile, by the activation procedure (§15.11) of
`mere store generation activate`, including the system profile's host
integration. Without `N` it activates the active generation's base, as
`mere history` shows it, so it undoes the change that made the active
generation; a second rollback continues to that generation's base rather
than returning to the generation just left. When the active generation's
own manifest cannot be read, it has no base, and the nearest older
readable generation is used. It reports how the target's
packages differ from those of the generation it replaces; `--dry-run`
reports the same and changes nothing. A profile with no active generation, an
active generation with no base, and a generation that does not exist or
whose manifest cannot be read are refused, and naming the active generation
changes nothing.

**Checking a root**: `mere doctor` reports, one check at a time, whether the
root is ready to use. It reads what is on disk, never the network, and changes
nothing. The checks are: the root has a store, which is what marks it
initialized (`store init --no-defaults` writes no configuration); the
configuration loads, a missing one loading as the defaults; at least one
repository is configured or discovered, a `warning` otherwise, since a root
may be meant only for local builds; each repository has a key it trusts installed, and
metadata that verifies, with how long ago it was synced; the store, profiles
and GC roots pass `mere store verify` without recomputing content hashes;
/etc matches the active system generation's defaults; and the kernel offers
the user namespaces and overlayfs that `mere shell` and builds need. Each check
is `ok`, `info`, `warning` or `problem`, with a summary and, where one exists,
the command to run next. A root that is not initialized is reported alone with
the machine's own checks, since nothing else can be looked at. /etc that
differs from its defaults is `info`, since editing it is normal, and missing
kernel features are a `warning`, since only some commands need them. Any
`problem` makes the command fail, with exit status 1 and the report still its
result.

**Project-local discovery**: A `profile.kdl` placed in any directory serves as
a declarative environment specification for `mere shell` (see §15.12).

#### 15.5 Realized Manifests

Every realized generation directory, of any profile, contains a `profile.kdl` using the same schema as spec #6. No separate "profile manifest" schema exists. Store paths are not stored in the manifest; they are derived from content-hash + name + version per spec #1.

#### 15.6 GC Roots Layout

GC roots are directory-namespaced to prevent collisions for system generations and pins. Named profiles are rooted directly by their kept generations, since `/mere/gc-roots/` is writable only by root.

**Structure**:
```
/mere/gc-roots/
├── profiles/
│   ├── system/
│   │   ├── current -> /mere/profiles/system/current
│   │   └── kept/
│   │       ├── gen-41 -> /mere/profiles/system/gen-41
│   │       └── gen-42 -> /mere/profiles/system/gen-42
└── pins/
    ├── keep-vim -> /mere/store/<hash>-vim-9.0
    └── keep-vim.note  (optional explanation)
```

**Direct named profile roots**:
- Each kept generation `/mere/profiles/<name>/gen-N/profile.kdl` is itself a live GC root
- There is no `/mere/gc-roots/profiles/<name>/` subtree for named profiles

**Root types**:

| Path                                  | Purpose                                           |
| ------------------------------------- | ------------------------------------------------- |
| `gc-roots/profiles/system/current`    | Active system generation                          |
| `gc-roots/profiles/system/kept/gen-N` | Retained system generations                       |
| `/mere/profiles/<name>/gen-N/profile.kdl` | Kept named-profile generation (direct root) |
| `gc-roots/pins/<pin-name>`            | Admin pins (store path references, requires root) |

#### 15.7 Retention Policy

Retention applies to the generation history of **every profile**, each profile separately.

**Rules**:
- Always keep `current`
- Keep the profile's last **K** generations (default K=2, configurable)
- Keep any generation with a `.keep` marker file inside

**Keep markers**:
```
/mere/profiles/<profile>/gen-N/.keep
/mere/profiles/<profile>/gen-N/.keep.note  (optional explanation)
```

**GC behavior**:
- Walks all roots under `/mere/gc-roots/`
- Walks the kept generations of every named profile under `/mere/profiles/<name>/`
- Collects reachable store paths from manifests and pins
- Deletes unreachable store paths
- Converts single-root named profiles and adopts a `root/` directory beside `current` (§15.3.1), before pruning
- Prunes generation directories of every profile not in its kept set (`current` or a named profile's active realization, last K, `.keep`); a broken profile is not pruned
- Never mutates roots in `/mere/gc-roots/`; changes a named profile's `current` only by conversion and adoption

#### 15.8 Profile Lifecycle Commands

**`mere profile list`**: Lists all profiles, each with its current generation, or none, and how many generations it has. A named profile that is broken (§15.3.1) or that the user cannot read is listed as such, with the reason, rather than failing the listing. A named profile holding a change from an older release awaiting adoption is listed with a warning (§15.3.1).

**`mere profile create <name> [--from <base>]`**:
- Without `--from`: Creates empty profile directory (no generations, no `current`)
- With `--from <base>`: Builds `<name>/gen-1/` from the base profile's active realization (§15.3.1) and switches `current` to it; the base's history is not copied
- Errors: profile exists, base doesn't exist, base has no realized state, name is `system`

**`mere profile delete <name>`**:
- Removes `/mere/profiles/<name>/` recursively
- Errors: doesn't exist, name is `system`

#### 15.9 `mere install` Integration

**Behavior** (`mere install [--profile <name>] <pkg...>`):
- Targets the system profile by default, `/mere/profiles/<name>/` with `--profile`
- Reads the `profile.kdl` of the profile's active realization (its current generation, §15.3.1) to determine the existing package set
- Adds the new package name(s) to the set (deduplicated by name)
- Resolves the full set and realizes a new generation under the profile's directory
- Activates it (§15.11): switches `current`, and for the system profile applies host integration and updates `/mere/gc-roots/profiles/system/`
- A named profile does NOT affect system or host `/usr`

**Auto-create**: If target profile doesn't exist, auto-creates it (empty, like `mere profile create <name>`).

**`mere uninstall` integration** (`mere uninstall [--profile <name>] <pkg...>`):
- Reads the `profile.kdl` of the target profile's active realization (§15.3.1) and removes the named package(s)
- Creates and activates a new generation from the remaining set
- If the package set becomes empty, realizes an empty generation

**`mere profile apply <file>`**:
- Reads the supplied `profile.kdl` (minimal or full form)
- For each package, resolves according to the input gradient (spec #6):
  content-hash → exact artifact, version/release → constrained resolution,
  name only → latest from repo
- Resolves the full set through the resolver (hashed packages enter as hard
  constraints, unhashed packages resolve normally)
- Builds and activates a new generation whose requested packages are exactly
  the file's: a requested package the file does not list is removed
- The resulting `profile.kdl` in the new generation is the fully resolved output
- Targets system profile by default; use `--profile <name>` for named profiles

#### 15.10 Generation Management Commands

Generation commands apply to any profile: the system profile by default, a named profile with `-p/--profile <name>`. A named profile's generations are managed by the user who owns it.

**`mere store generation list`**: Lists the profile's generations. Shows number, timestamp, kept status, active status.

**`mere store generation keep <N>`**: Creates `.keep` marker; for the system profile, also the GC root under `kept/`.

**`mere store generation unkeep <N>`**: Removes `.keep` marker; for the system profile, also the GC root from `kept/` unless the retention window still keeps it.

**`mere store generation delete <N>`**: Removes the generation directory and, for the system profile, its GC root. Error if generation is the profile's active realization (`current`, or as §15.3.1 finds it).

**`mere store generation activate <N>`**: Switches the profile's `current` to an existing generation (§8). For the system profile this is system activation, with host integration. For a named profile it only switches `current`, after checking that every store object the generation's manifest names is still present (with `--verify-store`, that each matches its hash): `mere store clean` may have removed the objects of a generation outside the retention window (§12).

#### 15.11 Atomic Publishing

Every profile publishes by atomic symlink replacement:

1. Build new generation at `/mere/profiles/<profile>/gen-<N+1>.staging/` and rename it to `gen-<N+1>/` once its `profile.kdl` is written
2. Create temp symlink: `/mere/profiles/<profile>/.current-new -> gen-<N+1>`
3. Atomic rename: `rename(".current-new", "current")`
4. For the system profile, update GC roots; for a named profile without the `root` compatibility link, such as on its first generation, create it (§15.3.1)

This switching step does not prune old generation directories. It only updates the active pointer and, for the system profile, GC roots; generation pruning happens later during `mere store clean`.

A shell or build that enters a named profile resolves its `current` once, on entry, and uses that generation for the whole session, so switching the profile meanwhile does not change a running environment. Nothing protects that generation from pruning while the session runs: once it leaves the kept set, `mere store clean` may remove it, as it may remove the store objects only it references.

The `/usr` symlink always points to `/mere/profiles/system/current` and never changes after bootstrap.

#### 15.12 `mere shell` and Project-Local Profiles

`mere shell` enters an isolated namespace with a profile's package tree as the environment.

**Resolution order**:
1. `mere shell --profile <name>` — use existing named profile `<name>`
2. `mere shell` (no args) — discover `profile.kdl` in the current working directory
3. `mere shell <path/to/profile.kdl>` — use the specified file

If none of these resolve, `mere shell` exits with an error.

**Project-local `profile.kdl`**: A `profile.kdl` placed in any directory serves as a declarative environment specification. When `mere shell` discovers it:
1. Read the file and parse package specifications
2. Compute a BLAKE3 hash of the file content; the shell's profile is
   `/mere/profiles/shell-<hash-prefix>/`
3. If every entry is locked and that profile has an active realization
   (§15.3.1), reuse it
4. Otherwise, resolve the file in reproduce mode (spec #6) under the usual
   repository refresh policy. If the profile has no active realization, or
   the resolution selects different artifacts from the ones it holds,
   realize the resolution as that profile's new generation
5. Enter the namespace with the resolved profile

**Caching**: A shell's profile is named after the file's content, so editing
the file selects a different profile. What the profile holds follows the
file's precision: a fully locked file always gets exactly its artifacts and is
never resolved again, while an unlocked entry tracks the repository, so a
shell built for `package "zig"` moves to a newer zig once the repository
offers one. When a shell's packages change this way, `mere shell` reports
each change on stderr. To keep a project's environment fixed, lock its file
(§15.13). Shell profiles are subject to normal GC.

**Example workflow**:
```
$ cd ~/projects/myapp
$ cat profile.kdl
profile {
    package "go"
    package "protobuf"
    package "grpcurl"
}
$ mere shell
# → resolves packages, builds/caches profile, enters namespace
# go, protobuf, grpcurl are available
```

#### 15.13 `mere profile lock`

`mere profile lock [file] [--update]` writes a file's resolved state back into
the file, so one committed `profile.kdl` holds both what a project asks for
and exactly what it gets. `file` defaults to `profile.kdl` in the current
directory.

- **Without `--update`**: resolve the file in reproduce mode. Locked entries
  keep their state, except one whose `constraint` no longer allows its
  `version`, which is resolved again from its constraint and reported. When
  any entry is resolved again, the file's dependency entries were chosen for
  the old artifact, so they are held only as preferences: each keeps its
  artifact while the new resolution still needs it and allows it, and moves
  or is removed otherwise. Every other requested entry is resolved and gains
  `version`, `release` and `content-hash`; dependencies are added with
  `requested=#false`. Locking an already locked file changes nothing.
- **With `--update`**: resolve the file in update mode, ignoring its state, and
  replace every entry's state with the new resolution. Dependencies no longer
  needed are removed.
- Intent is preserved exactly: `requested` and `constraint` are written as
  the file stated them, with an entry that had only a `version` recording
  `constraint="==<version>"` so its pin survives an update.
- Only package entries change. Each entry the resolution keeps is rewritten
  in place in canonical form (§6), entries it no longer needs are removed, and
  new entries are added, sorted by name, at the end of the `profile` block.
  Comments, blank lines, the order of entries and any other nodes stay as
  written, and locking the same resolution twice produces identical bytes.
  A removed entry takes its line, and a comment at the end of that line,
  with it when nothing else is on the line. A package listed twice keeps its
  first entry. Added lines use the file's line endings. `schema-version` and
  other top-level content are left as written.
  If the file's layout cannot be followed, or a package's name is written in
  a form the layout cannot be checked against (an escaped string, for
  example), the whole file is written in canonical form with a warning that
  its comments were not kept.
- The file is replaced atomically. Locking only resolves: it installs nothing
  and does not change any profile.

A locked file is the project's lock and its specification at once, so an
upgrade appears as a diff of that one file.

**Activation / rollback** (`mere store generation activate [-p <profile>] <N>`): Same atomic procedure as publishing (§15.11), switching to an existing generation. System activation also applies system-specific host integration such as `/etc` template processing.

---

## Archive Format

### 16. Archive Format Details

#### Format
- **Tar variant**: POSIX pax (via libarchive)
- **Compression**: zstd, fixed level 19

#### Extended Attributes
- **Not preserved by default**

#### Hardlinks
- **Preserved** in archives
- Inability to recreate hardlinks during extraction is an **error** (no silent degradation to copies)

#### Hardlink Identity Semantics

Hardlinks are treated as **file content**, not inode identity.

When computing the store content hash:
- Each path entry is hashed independently
- Multiple hardlinked paths with identical content hash identically
- Inode identity and link count are NOT part of the hash

**Normative invariant**: Store identity represents *observable filesystem content*, not inode topology.

The requirement to preserve hardlinks during extraction exists for runtime correctness and space efficiency, not identity stability.

#### Path Limits
- Follow pax + filesystem limits
- Extraction failures due to path length are errors

#### Security (Extraction)
- **No absolute paths** - reject entries starting with `/`
- **No path traversal** - reject entries containing `..` that escape destination
- Extraction **must stay within destination root**
- Violations are hard errors, not warnings

#### Error Handling
- Any extraction failure is an error
- No partial extraction (all-or-nothing)
- Errors reported with entry path and reason

---

### 16.1 File Deduplication During Package Creation

**Automatic deduplication** is performed during package creation to reduce archive size and storage footprint.

#### Algorithm

Before creating the tar archive, the staging directory is deduplicated in-place:

1. **Scan**: Walk the staging directory and collect all regular files
2. **Hash**: Compute BLAKE3 hash for each file's content
3. **Identify duplicates**: Group files by content hash
4. **Select canonical**: For each group, the first file encountered becomes the canonical file
5. **Replace duplicates**: All other files in the group are deleted and replaced with hard links to the canonical file
6. **Archive**: Create tar archive with libarchive, which preserves the hardlinks

#### Canonical File Selection

The canonical file (hardlink target) is determined by **directory traversal order**.

**Example**: In a busybox package:
- If `sbin/arping` is encountered first during traversal, it becomes the canonical file
- All other busybox utilities (`bin/busybox`, `bin/ls`, `bin/cat`, etc.) become hardlinks to `sbin/arping`

**Properties**:
- **Deterministic**: Same directory structure produces same result
- **Simple**: No complex heuristics for "best" canonical file
- **Correct**: Hardlinks are symmetric - any file can be the target

#### Implementation

**Invocation**: Deduplication is performed internally by `archive.createPackageArchive()` in `src/archive.zig` before tar creation

**Memory**: Uses arena allocator for temporary hash map and path strings

**Error handling**: Returns `ArchiveError.FileSystem` on I/O failures

#### Benefits

**Space savings**:
- **Archive size**: Hardlinks take minimal space in tar format (~100 bytes per link vs full file content)
- **Compression**: Less unique data to compress
- **Bandwidth**: Smaller packages to download
- **Store footprint**: Hardlinks preserved after installation

**Performance**:
- **Faster compression**: Less data to compress
- **Faster extraction**: Less data to decompress and write

**Common use cases**:
- **Busybox packages**: 300+ utilities, all the same binary (~30MB → ~1MB)
- **Duplicate libraries**: Multiple copies of the same library file
- **Documentation**: Identical files in different locations
- **Static binaries**: Multiple copies of the same statically-linked binary

#### Example

A busybox package before deduplication:
```
bin/busybox    (1.2 MB)
bin/ls         (1.2 MB, identical to busybox)
bin/cat        (1.2 MB, identical to busybox)
bin/grep       (1.2 MB, identical to busybox)
... (300+ more utilities)
```

After deduplication:
```
bin/busybox    (1.2 MB)
bin/ls         (hardlink to bin/busybox)
bin/cat        (hardlink to bin/busybox)
bin/grep       (hardlink to bin/busybox)
... (300+ more hardlinks)
```

Archive size: ~30MB → ~1.2MB (before compression)

#### Interaction with Content Hash

**Normative rule**: Deduplication happens **before** content hashing.

The content hash (used in store paths) is computed over the **deduplicated** staging directory.

**Properties**:
- Packages with identical content produce identical hashes, regardless of whether files were originally duplicates or hardlinks
- The hash reflects the logical content, not the physical layout
- Rebuilding a package with the same content produces the same hash

#### Preservation Through Pipeline

Hardlinks are preserved through the entire pipeline:

1. **Build**: Recipe installs files to staging directory (may contain duplicates)
2. **Deduplication**: Duplicates replaced with hardlinks in staging directory
3. **Archiving**: libarchive creates tar with hardlink entries
4. **Compression**: zstd compresses the tar (hardlinks already deduplicated)
5. **Extraction**: libarchive recreates hardlinks during extraction
6. **Store**: Hardlinks preserved in content-addressed store

**Verification**: After extraction, files that were hardlinks in the archive remain hardlinks in the store (same inode).

---

## Package Manifest

### 17. PackageManifestV1 Binary Format

The package manifest is the authoritative source of package metadata, using a deterministic binary encoding.

**File locations**:
- Archive: `.mere/manifest.v1` and `.mere/manifest.v1.sig`
- Store: `<store_root>/.mere/manifest.v1` and `<store_root>/.mere/manifest.v1.sig`

**Binary format** (canonical byte layout, all integers little-endian):

| Offset        | Field          | Size              | Description                        |
| ------------- | -------------- | ----------------- | ---------------------------------- |
| 0             | magic          | 8 bytes           | ASCII `"MEREMFST"` (Mere Manifest) |
| 8             | schema_version | u32 LE            | Must be `1` for v1                 |
| 12            | created_at     | u64 LE            | Unix epoch seconds                 |
| 20            | release        | u32 LE            | Package release number             |
| 24            | arch_len       | u32 LE            | Length of arch string              |
| 28            | arch           | arch_len bytes    | Architecture (e.g., `x86_64`)      |
| 28+arch_len   | name_len       | u32 LE            | Length of name string              |
| 28+arch_len+4 | name           | name_len bytes    | Package name                       |
| ...           | version_len    | u32 LE            | Length of version string           |
| ...           | version        | version_len bytes | Package version                    |
| ...           | content_hash   | 32 bytes          | Raw BLAKE3 hash (not hex)          |

**Total size**: 8 + 4 + 8 + 4 + 4 + arch_len + 4 + name_len + 4 + version_len + 32 bytes

**Field ordering is part of the canonical definition** - do not reorder fields.

The byte layout is shared by manifest formats v1-v5; the filename and `schema_version` select the immutable verification contract. New packages write `.mere/manifest.v5`, use the existing domain-separated signature envelope, and bind `content_hash` to store identity v4. Manifest v4 retains store identity v3 and MUST NOT be reinterpreted.

**Required fields (v1)**:
- `schema_version`: Must be `1`
- `name`: Package name (UTF-8, no null bytes)
- `version`: Package version (UTF-8, no null bytes)
- `release`: Release number (positive integer)
- `arch`: Architecture string (`x86_64`, `aarch64`, `any`)
- `content_hash`: 32-byte BLAKE3 hash of the realized payload plus canonical `.mere/meta.kdl`
- `created_at`: Unix timestamp when package was built (informational; surfaced in metadata for auditing and display)

**Signature file** (`manifest.v1.sig`):
- Exactly 64 bytes: raw Ed25519 signature
- Signs the exact bytes of `manifest.v1`
- Verification tries each allowlisted repo key until one verifies

**Validation rules**:
1. Magic must be exactly `"MEREMFST"`
2. Schema version must be `1` (reject unknown versions)
3. All string lengths must be reasonable (< 1024 bytes)
4. content_hash must match computed store content hash
5. Signature must verify against an allowlisted key

---

### 18. Profile Build Algorithm

A profile realization is a **symlink tree projection** of store contents. Generation directories contain symlinks into `/mere/store/`, not copied files.

**Structure** (note: content under `usr/` subtree, metadata outside):
```
/mere/profiles/system/gen-42/
├── profile.kdl          # Generation metadata (NOT under usr/)
└── usr/                   # REQUIRED - visible at /usr after activation
    ├── bin/               # Symlinks to store paths
    │   ├── sh -> /mere/store/<hash>-busybox-1.0/bin/sh
    │   └── ls -> /mere/store/<hash>-coreutils-9.0/usr/bin/ls
    ├── lib/
    │   └── libc.so.6 -> /mere/store/<hash>-musl-1.2/lib/libc.so.6
    └── share/
        └── ...
```

**Build algorithm**:

Input: Ordered list of packages (already resolved via dependency resolver)

```
for each package in resolved_packages:
    store_root = /mere/store/<hash>-<name>-<version>/
    for each path in package's file tree (excluding .mere/*, etc/*):
        # No path canonicalization - packages can use bin/, usr/bin/, etc.
        profile_path = profile_root + "/" + relative_path
        store_target = store_root + "/" + relative_path

        if path is directory:
            create directory at profile_path (if not exists)
        else if path is file or symlink:
            if profile_path not seen:
                create symlink: profile_path -> store_target
                record (profile_path, store_target) in seen_paths
            else if seen_paths[profile_path] == store_target:
                skip (identical, idempotent)
            else:
                ERROR: path conflict between packages
```

**Conflict handling**:
- Path conflicts are **hard errors** by default
- A path that one package provides as a file or symlink and another package needs as a directory is a path conflict. For example, `usr/lib64` as a symlink conflicts with `usr/lib64/libb.so`. It MUST be reported before any entry is written
- Realization MUST NOT write through a symlink below the profile root, even when the plan is wrong. A projected symlink leads into the store, so following one would change a store object
- The entries of a generation MUST depend only on its selected packages, planned from each package's `.mere/projection.v1`. The parent generation MUST NOT affect them. An entry of the parent MAY be hard-linked into the new generation instead of being created, but only when it is a symlink with exactly the planned target
- No implicit resolution via repo priority or package order

**Symlink granularity**: File-level symlinks by default. Directory symlinks are not used because:
- Precise conflict detection on individual paths
- Deterministic behavior regardless of package order
- Simpler validation (each symlink is independent)

#### 18.1 External Scaffolding and /usr Structure (No Path Canonicalization)

The system `/usr` directory and its subtree symlinks are **external scaffolding** - they are NOT managed by Mere. They are established by bootstrap/installer (or base system setup) as stable invariants.

**Required structure**:

```
/usr/                           # Real directory (NOT a symlink)
├── local/                      # Real directory, unmanaged, persistent
├── bin -> /mere/profiles/system/current/usr/bin
├── sbin -> /mere/profiles/system/current/usr/sbin
├── lib -> /mere/profiles/system/current/usr/lib
├── share -> /mere/profiles/system/current/usr/share
├── libexec -> /mere/profiles/system/current/usr/libexec  # Optional
└── include -> /mere/profiles/system/current/usr/include  # Optional
```

Optional: `/bin`, `/sbin`, `/lib` may exist as compatibility symlinks:
```
/bin -> /usr/bin
/sbin -> /usr/sbin
/lib -> /usr/lib
```

**Implications**:
- Mere MUST NOT modify `/usr`, `/usr/local`, or the subtree symlinks (`/usr/bin`, `/usr/lib`, etc.)
- `/usr` MUST be a real directory (MUST NOT be a symlink)
- `/usr/local` MUST be a real directory reserved for admin use
- Packages can use any path structure: `bin/`, `sbin/`, `lib/`, `usr/bin/`, etc.
- No path canonicalization is performed during profile realization
- Profile realizations contain whatever directory structure the packages provide

**What this means for packages**:
- Packages shipping `bin/foo` will have `bin/foo` in the realization
- Packages shipping `usr/bin/foo` will have `usr/bin/foo` in the realization
- Both are valid and will be accessible via the external scaffolding symlinks
- Packages MUST NOT ship any content under `usr/local/` - such packages MUST be rejected

#### 18.2 /etc Path Handling

Package-provided configuration MUST NOT be projected directly into the profile realization.

**Rules**:
- `etc/*` paths encountered in payloads during profile realization MUST be **ignored** (not symlinked into the realization)
- Configuration defaults are supplied under `${store_root}/etc-defaults/**` and applied at activation time using the drift-reporting rules in spec #13
- This maintains the separation between immutable package content and host-owned `/etc`

**What gets symlinked**:
- All files under `usr/`, `bin/`, `sbin/`, `lib/` in store packages map to corresponding profile subtrees
- `etc/` paths are **excluded** from profile realization (defense in depth)
- `etc-defaults/` paths ARE included (for template processing at activation time)
- Symlinks in store are re-created as symlinks in profile (pointing to store location)
- Directories are created (not symlinked) to allow merging from multiple packages

**Validation** (after build, before publish or activation):
- Run profile realization validator (spec #7) on all created symlinks
- Verify profile.kdl is valid and matches built content
- Ensure no symlinks escape boundaries

---

### 19. Generation Numbering

**Rule**: Next generation number = 1 + max existing `gen-N` directory under the profile's directory, `/mere/profiles/<profile>/`.

**Algorithm**:
```
scan /mere/profiles/<profile>/ for directories named exactly "gen-<N>", N all digits
(so "gen-<N>.staging" never counts)
extract N from each match
next_generation = max(all N values) + 1
if no matches exist: next_generation = 1
```

**Properties**:
- No separate counter file (filesystem is the source of truth)
- Survives manual deletion of generations
- Deterministic and inspectable
- Gaps in sequence are allowed (e.g., after GC deletes old generations)
- Each profile numbers its own generations

**Edge cases**:
- Empty profile (no generations): first generation is `gen-1`
- Only non-matching directories: first generation is `gen-1`
- Building: realize into `gen-<N>.staging`, then rename it to `gen-<N>`. Builds of a profile serialize on the store lock, so a `gen-<N>.staging` found before a build was left by an interrupted one and is removed first

---

### 20. /usr Structure and /usr/local Preservation

#### 20.1 Goal

Preserve traditional `/usr/local` semantics (admin-installed, unmanaged, persistent) while keeping Mere's system content generation-switched and fully reproducible.

#### 20.2 Definitions

**Managed paths**: Filesystem locations whose contents are provided by the active system profile generation.

**Unmanaged paths**: Filesystem locations reserved for the system administrator; Mere MUST NOT write to or manage them.

#### 20.3 /usr MUST be a Real Directory

On a Mere-managed system:

- `/usr` MUST be a real directory on the host filesystem
- `/usr` MUST NOT be a symlink into `/mere/profiles/...`

**Rationale**: If `/usr` is a symlink, then `/usr/local` becomes implicitly generation-scoped, which violates the intended semantics of `/usr/local`.

#### 20.4 /usr/local MUST be Unmanaged and Persistent

`/usr/local` MUST be a real directory on the host filesystem.

`/usr/local` MUST be treated as unmanaged:

- Mere MUST NOT write to `/usr/local`
- Mere MUST NOT template, merge, or otherwise manage `/usr/local`
- Activation MUST NOT modify `/usr/local`
- GC MUST NOT consider `/usr/local` content as store-reachable state
- `/usr/local` MUST remain stable across activations and generations

#### 20.5 /usr Subtree Symlinks Define the Managed System View

Mere-managed system content under `/usr` MUST be represented via symlinks for each relevant subtree, pointing to the active system profile generation.

**At minimum, the following paths MUST be symlinks**:

```
/usr/bin -> /mere/profiles/system/current/usr/bin
/usr/sbin -> /mere/profiles/system/current/usr/sbin
/usr/lib -> /mere/profiles/system/current/usr/lib
/usr/share -> /mere/profiles/system/current/usr/share
```

**Optional but RECOMMENDED if used by packages in the ecosystem**:

```
/usr/libexec -> /mere/profiles/system/current/usr/libexec
/usr/include -> /mere/profiles/system/current/usr/include
```

**Notes**:

- The exact set of symlinked subtrees is the contract
- If your packaging policy never installs headers, `/usr/include` may remain absent or unmanaged
- Activation only switches `/mere/profiles/system/current`; it does not rewrite these symlinks

#### 20.6 Packages MUST NOT Install into /usr/local

Package builds and activations MUST enforce:

- No package may claim provisions under `/usr/local/**`
- No package may install files into `/usr/local/**`
- If a built package attempts to stage outputs into `/usr/local`, the build or packaging step MUST fail with a clear error identifying the offending paths

This rule applies regardless of whether `/usr/local` exists in the build namespace; `/usr/local` is reserved and out-of-band by definition.

#### 20.7 Activation MUST Treat /usr/local as a Boundary

During system activation and profile realization:

- Mere MUST NOT create, remove, or modify `/usr/local`
- Path conflict detection MUST treat `/usr/local/**` as reserved and non-overridable

#### 20.8 Activation Switches `current` Only

System activation consists solely of updating the profile pointer:

```
/mere/profiles/system/current -> gen-N
```

No other system-global symlinks are required to change during activation. The `/usr` subtree symlinks (`/usr/bin`, `/usr/lib`, etc.) never change after bootstrap.

#### 20.9 Generation Structure Requirements

**Normative rules**:
- Generation metadata (e.g., `profile.kdl`) MUST be placed at the generation root, NOT under any package content directories
- Packages may provide content under `usr/`, `bin/`, `sbin/`, `lib/` - all are valid
- No path canonicalization is performed - packages freely choose their layout
- External scaffolding (system symlinks) determines visibility
- Generations may legitimately lack `usr/` if no package provides it - empty directories are not required

**Example generation structure**:
```
/mere/profiles/system/gen-42/
├── usr/                    # Optional - only if packages provide usr/ content
│   ├── bin/
│   ├── lib/
│   └── share/
├── bin/                    # Optional - only if packages provide bin/ content
├── lib/                    # Optional - only if packages provide lib/ content
└── profile.kdl           # REQUIRED - generation metadata at root
```

#### 20.10 Expected State Before Mere Operates

```
/usr/                       # Real directory
├── local/                  # Real directory, unmanaged
├── bin -> /mere/profiles/system/current/usr/bin
├── sbin -> /mere/profiles/system/current/usr/sbin
├── lib -> /mere/profiles/system/current/usr/lib
└── share -> /mere/profiles/system/current/usr/share

/mere/profiles/system/current -> gen-<N>  (or doesn't exist yet)
```

**mere's responsibilities**:
- Create new generation directories (`/mere/profiles/system/gen-<N+1>/`)
- Atomically switch `/mere/profiles/system/current` symlink
- Never touch `/usr`, `/usr/local`, or the `/usr` subtree symlinks

**mere's assumptions**:
- `/usr` is a real directory with subtree symlinks as described above
- `/usr/local` is a real directory and remains unmanaged
- `/mere/profiles/` directory exists and is writable
- `/mere/store/` directory exists and is writable

**If assumptions not met**: Operations that require profile switching fail with clear error. No attempt to "fix" or "initialize" the system structure.

---

### 21. Pin System

Pins are explicit user-controlled GC roots that also influence dependency resolution.

**Storage**: Pins are named symlinks under `/mere/gc-roots/pins/` pointing to store paths.

```
/mere/gc-roots/pins/
├── my-toolchain -> /mere/store/<hash>-llvm-20.1/    # pin named "my-toolchain"
├── my-toolchain.note                                # optional explanation
├── foo -> /mere/store/<hash>-foo-1.0/              # pin named "foo"
└── ...
```

**Pin target**: Always a specific store path (`/mere/store/<hash>-<name>-<version>/`). Pins are concrete artifacts, not version constraints or abstract requirements.

**Pin naming**:
- User-chosen label (e.g., `my-toolchain`, `stable-compiler`)
- Default suggestion: package name (for common case of "pin the current foo")
- Multiple pins to different versions of the same package are allowed (different pin names)

**Optional note file**: `<pin-name>.note` is plain text. Tools ignore content.

**Pin matching semantics** (for resolver integration):

Pins are indexed by **package name only**. Pins do not match provision identifiers directly.

When the resolver needs to select a package:
1. **Direct package requirement** (e.g., "need package foo"):
   - Check if any pin's target is a store path for package `foo`
   - If found, use the pinned store path (overrides version selection)
2. **Provision requirement** (e.g., "need bin:sh"):
   - Compute candidate provider packages
   - If any candidate package has a pin, prefer the pinned one(s) via pins-first ordering
   - Pins do not "magically match" provisions; they influence provider selection when the pinned package is among candidates

**CLI commands** (all require root):
- `mere store pin add <store-path> [--name <label>]` - create pin (default name: package name from store path)
- `mere store pin remove <name>` - remove pin
- `mere store pin list` - list all pins with their targets

**Validation**:
- Pin target must be a valid store path (exists, matches `<hash>-<name>-<version>` format)
- Pin name must be a valid filename (no `/`, reasonable length)
- Creating a pin with an existing name is an error (use unpin first)

**GC behavior**: Pinned store paths are always reachable. GC will not delete a store path that is the target of any pin.

---

## System Initialization

### 22. mere store init - System Layout Initialization

`mere store init` initializes and validates the selected Mere filesystem layout and permissions. It is the supported mechanism for creating and repairing critical `/mere` directories. On a fresh root, it also installs the authenticated official repository configuration and public key unless `--no-defaults` is supplied.

**Requirements**:
- MUST be run with write permission to the selected root; root privileges are needed only for a root-owned system prefix
- MUST be idempotent (safe to run multiple times)
- MUST report all changes made
- MUST preserve existing configuration and key files
- MUST NOT modify packages or profiles

#### 22.1 Purpose

`mere store init` exists to:
- Ensure required directory modes and layout
- Install missing official repository defaults through the existing first-use command
- Authenticate the official public key against a fingerprint approved in the release binary
- Preserve custom configuration and keys rather than merging or replacing them implicitly
- Provide a reproducible installation baseline

#### 22.2 Scope

`mere store init` is responsible for:
- Creating required directories
- Setting required modes and sticky bits
- Validating existing installations
- On a fresh root, downloading and validating the official configuration and public key over HTTPS
- Publishing the public key before the configuration, without replacing existing files
- Reporting misconfigurations and incomplete bootstrap

`mere store init` MUST NOT:
- Install packages
- Activate profiles
- Modify store contents
- Perform GC
- Replace or merge existing repository configuration
- Replace existing public keys

An existing custom config is preserved. `--no-defaults` skips network access and repository bootstrap for offline or custom setups.

#### 22.3 Required Directory Layout

After successful `mere store init`, the directory layout includes:

```
/mere/
├── config.kdl        # installed for a fresh root unless --no-defaults is set
├── keys/
│   └── mere.pub      # installed when the config trusts the release-pinned key
├── dev/
│   ├── build/
│   ├── repo/
│   ├── outputs/
│   └── cache/
│       ├── sources/
│       └── build/
├── cache/
│   ├── packages/
│   └── repos/
├── gc-roots/
│   └── profiles/
├── profiles/
│   └── system/
└── store/
```

`config.kdl` and `mere.pub` are omitted when `--no-defaults` is used or an existing custom setup makes them unnecessary. If any required directory is missing, `mere store init` MUST create it.

#### 22.4 Ownership and Permissions

`mere store init` enforces directory modes and sticky-bit requirements. Ownership follows the invoking user for a user-owned prefix; init does not change directory ownership.

**Sticky-bit semantics** (mode 1777):
- World-writable: any user can create new entries
- Sticky bit: only owner (or root) can delete/rename entries
- Enables unprivileged contribution while protecting existing content

#### 22.5 Hardening Rules

During `mere store init`, the implementation MUST:
- Ensure all required directories exist
- Apply correct modes and sticky bits
- Refuse paths that exist as non-directories
- Preserve existing configuration and key files
- Stage and validate bootstrap downloads in a 0700 private directory under writable `/tmp` before acquiring the store mutation lock; require `/tmp` to be owned by root or the invoking user, and require the sticky bit when it is group/world-writable
- Restrict bootstrap requests and redirects to HTTPS with a 60-second total timeout and a 15-second connect/stall timeout
- Cap the config transfer at 16 KiB and the public-key transfer at its fixed 48-byte Mere key-file size
- Accept only one `mere` repository at the release-approved URL, with default repository/global settings and at most eight approved fingerprints; the structured config is under 1 KiB, leaving room for comments and formatting
- Require the downloaded config to trust the current release key and the public key to match its BLAKE3 fingerprint
- Publish the authenticated key before its config using durable no-replace publication
- Treat post-rename durability failures as visible-but-not-durable and allow a retry to sync existing entries safely

The currently approved fingerprint is `eb3877e48560eaa832db2901e6b6ed36798d49831c76ffb66a2eb20010611265`. The release binary carries this trust anchor independently of the downloaded config and key. For rotation, release a binary containing the new approved fingerprint before changing the endpoint key. During overlap, preserve any existing key file and publish the current key under a fingerprint-specific `.pub` filename. Older binaries fail closed when they encounter a key they do not approve.


During system profile activation, the implementation MUST harden each referenced store object:
- Recompute content hash and verify against manifest (mandatory)
- Change ownership to `root:root` recursively
- Set read-only permissions recursively
- Set filesystem immutable flag (`FS_IMMUTABLE_FL` via `ioctl(fd, FS_IOC_SETFLAGS)`) on all files and directories recursively
- If the filesystem does not support immutable flags: emit a single warning per operation (not per file) and proceed. The store is still protected by ownership and permissions, but not against accidental root writes through symlinks.

Any violation MUST be reported. Silent repair is not permitted without user-visible output.

#### 22.6 Validation Mode

`mere store init` provides a validation-only mode that performs verification and reports deviations without making changes.

```bash
mere store init --dry-run  # short: -n
```

**Behavior**:
- Inspect directories and existing bootstrap files
- Make no filesystem changes and make no network requests
- Report directory repairs and any official config/key downloads that a normal run would attempt
- Preserve all existing files

**Output example**:
```
Would create /tmp/mere-root/mere/keys (mode 0755)
Would download and install official repository configuration: /tmp/mere-root/mere/config.kdl
Would download and install official repository key: /tmp/mere-root/mere/keys/mere.pub

Summary: 3 changes would be applied
```

#### 22.7 Repair Mode

`mere store init` (default behavior) applies repairs when deviations are found. The command is idempotent: running it multiple times when the layout already conforms is a no-op and reports no changes.

- Create missing directories
- Correct directory modes
- Apply sticky-bit
- Install only missing official config/key files that pass the release trust checks
- Report all changes made

**Output example**:
```
Created /mere/keys (mode 0755)
Installed official repository key: /mere/keys/mere.pub
Installed official repository configuration: /mere/config.kdl

Summary: 3 changes applied
```

#### 22.8 Optional Flags

| Flag               | Behavior                                                                      |
| ------------------ | ----------------------------------------------------------------------------- |
| `--dry-run` / `-n` | Show intended actions only; make no changes and make no network requests     |
| `--no-defaults`    | Initialize directories only; skip official config and key downloads          |
| `--verbose`        | Explain each operation in detail                                              |

**Example dry-run output**:
```bash
$ mere store init --dry-run
Would create /mere/profiles/system
Would fix permissions on /mere/dev/build (0755 -> 1777)

Summary: 2 changes would be applied (dry-run, no changes made)
```

#### 22.9 Failure Semantics

`mere store init` MUST fail if:
- Required directories cannot be created or repaired
- Bootstrap downloads fail or exceed documented limits
- The bootstrap config has an unexpected repository identity or an unapproved fingerprint
- The public key is malformed or its fingerprint differs from the release-approved identity
- An existing file conflicts with the bootstrap destination
- A durable publication is visible but its directory update could not be persisted

**Failure handling**:
- Download and validation failures MUST happen before default config/key publication
- Existing configuration and keys MUST remain untouched
- The authenticated key is published before its config; interruption between those steps is safe to retry
- No-replace publication prevents a concurrent initializer from overwriting a user's file
- All failures MUST include actionable error messages

**Example failure**:
```
Error: /mere/store is not a directory
Refusing to proceed because the path conflicts with the required store layout
Resolve the conflicting path and run 'mere store init' again
```

#### 22.10 Relationship to Other Commands

**Assumptions**:
- `mere install` assumes `mere store init` has been run
- `mere store clean` assumes validated layout
- `mere activate` assumes hardened profiles
- No command except `mere store init` may create top-level `/mere` directories

**Bootstrap order**:
1. `mere store init --dry-run` to preview directory repairs and default downloads without network access
2. `mere store init` to create the layout and, for a fresh root, download and validate the official config and key; `--no-defaults` opts out
3. `mere profile create` and `mere install` to populate a profile
4. `mere activate` when switching a native system profile

#### 22.11 Rationale

This design ensures:
- **Predictable system layout**: No hidden setup steps
- **No ambient trust**: the official key is accepted only when its fingerprint matches the release-approved identity
- **Explicit initialization**: official defaults are installed only by `store init` and can be skipped with `--no-defaults`
- **Custom setup is preserved**: existing config and keys are never silently merged or replaced

**Alignment with Mere principles**:
- **Filesystem as truth**: Layout is inspectable and verifiable
- **Atomicity over cleverness**: Each directory operation is atomic
- **Facts separate from policy**: directory modes remain explicit, while the official repository trust anchor is pinned by the release binary
- **Legibility over abstraction**: plain directories and inspectable KDL configuration

---

## Non-Goals (Explicit)

This specification explicitly does NOT:

- **Introduce global policy**: All policy is local or user-configured
- **Encode provenance or build purity**: Content identity is observable filesystem state
- **Require network trust or timestamps**: Time is advisory; cryptographic signatures provide integrity
- **Add hidden mutable state**: All state is inspectable via filesystem

All specifications preserve Mere's core principles:

| Principle                   | Manifestation                                   |
| --------------------------- | ----------------------------------------------- |
| Filesystem as truth         | Generation validity, GC roots, store identity   |
| Atomicity over cleverness   | Symlink switching, no partial states            |
| Facts separate from policy  | Manifests describe; configs decide              |
| Legibility over abstraction | Plain files, symlinks, deterministic algorithms |

---

## 23. Recipe `package.files` Semantics

This section defines the authoritative behavior for `files` entries in recipe `package` nodes.

### 23.1 Variable Expansion in `files`

`files` entries are interpolated at recipe-parse time using the same interpolation engine as phase scripts.

Supported placeholders:
- `${recipe.name}`
- `${recipe.version}`
- `${recipe.release}`
- `${recipe.url}`
- `${recipe.description}`
- `${recipe.arch}` (only when architecture has been resolved; see 23.3)
- `${vars.<key>}`

Unsupported or malformed placeholders are handled using recipe interpolation error rules.

### 23.2 Pattern Matching Rules

`files` patterns are matched using POSIX `fnmatch(3)` semantics with pathname-aware matching enabled (`FNM_PATHNAME`).

Normative rules:
- Matching is performed against paths relative to `${DESTDIR}`.
- Leading `/` is not used in recipe patterns.
- `*`, `?`, and bracket expressions (`[abc]`, `[a-z]`) follow `fnmatch(3)` behavior.
- `/` is treated as a path separator and is not matched by `*` when pathname-aware matching is enabled.
- Custom wildcard extensions are not supported.
- In particular, `**` has no special recursive meaning.
- One custom shorthand is supported on top of `fnmatch`: a pattern ending in `/` means "all files under this directory recursively".
- Example: `usr/share/doc/` matches `usr/share/doc/pkg/README` and `usr/share/doc/pkg/nested/guide.txt`.
- Exclusion patterns are supported: a pattern beginning with `!` is an exclusion filter.
- Exclusion patterns use the same matching rules after stripping the leading `!`.
- Match decision per path:
  - The path MUST match at least one inclusion pattern (pattern not starting with `!`).
  - The path MUST NOT match any exclusion pattern (pattern starting with `!`).
- Example: `usr/bin/*` with `!usr/bin/ncurses6-config` includes all `usr/bin/*` except `usr/bin/ncurses6-config`.

### 23.3 Pattern Authoritativeness

The `files` list is authoritative at per-pattern granularity.

Normative invariant:
- Every inclusion pattern (`files` entry not starting with `!`) MUST match at least one collected path.
- If any inclusion pattern matches zero paths, artifact collection MUST fail with a hard error.
- Exclusion patterns are filters and are NOT required to match any path.

### 23.4 Architecture Guidance

`recipe.arch` is resolved during recipe parsing from `archs` against the host architecture.

Normative rules:
- If `archs` is omitted, `recipe.arch` may be unset.
- `${recipe.arch}` MUST only be used when `archs` is declared and resolvable.
- Architecture-independent recipes SHOULD declare `archs "any"` instead of relying on an implicit default.
