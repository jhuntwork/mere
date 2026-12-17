# mere

`mere` is the package manager and system-management tool for
[Mere Linux](https://merelinux.org), a lightweight Linux distribution built on
musl libc.

It takes the properties that make Nix compelling — an immutable package store,
atomic upgrades, build isolation, safe rollbacks — and keeps them close to
traditional Unix instead of fighting it. The system is designed to be legible:
everything lives on disk in a form you can read, inspect, and understand.

## How It Works

Packages are stored as immutable objects in a content-addressed store at
`/mere/store`. Each object is identified by a BLAKE3 hash of its contents, so
identity is unambiguous and multiple versions coexist safely.

Profiles are symlink trees that reference store objects. A system profile
defines which packages are visible; activating a new configuration creates a
new generation and swaps a single symlink. Rollback is the same operation in
reverse.

On a native Mere system, the root directories (`/bin`, `/lib`, `/usr/bin`, ...)
are themselves symlinks into the active profile, so switching generations
changes the entire system view atomically.

## Design Principles

- **Immutable store** — package payloads live in a content-addressed store; changing contents produces a new object
- **Generation-based profiles** — every generation is a fully realized tree of selected store objects
- **Atomic switching** — activation is one pointer swap after the target generation is built
- **Isolated builds** — packages are built in a synthetic root via mount namespaces and chroot
- **Explicit trust** — repos and packages are accepted only when Ed25519 signatures verify against trusted keys
- **Filesystem as truth** — store objects, profiles, manifests, and repository databases are all inspectable on disk

## Try It

`mere` is a statically linked binary that runs on any Linux system. You can
try it alongside your existing distribution — everything lives under `/mere`
and won't interfere with your host system.

### 1. Download

Grab the latest release for your architecture:

```sh
# x86_64
curl -Lo mere https://github.com/jhuntwork/mere/releases/download/v0.30.0/mere-0.30.0-linux-x86_64

# aarch64
curl -Lo mere https://github.com/jhuntwork/mere/releases/download/v0.30.0/mere-0.30.0-linux-aarch64

sudo install -m 755 mere /usr/local/bin/
```

### 2. Initialize

Preview the filesystem changes, then initialize the store:

```sh
sudo mere store init --dry-run
sudo mere store init
```

Releases up to v0.23.2 only create the directories; build from source or use a later release for the default repository setup below. For a fresh root, initialization also downloads the official repository
configuration and public key. It accepts the key only when its fingerprint
matches the identity approved in the release binary, requires HTTPS for the
request and any redirects, and publishes the key before the configuration.
Existing configuration and keys are preserved. If `mere.pub` already contains another key, the current official key is added alongside it under a fingerprint-specific `.pub` filename rather than replacing it. Bootstrap stages its downloads in a private directory under `/tmp`, which must be writable. Use `--no-defaults` for
offline setup or a root where you will provide custom repositories and keys
manually:

```sh
sudo mere store init --no-defaults
```

`--root PATH` and `MERE_ROOT` apply to initialization as well as later
commands. A user-owned alternate root can be initialized without root
privileges when the user can write to that prefix.


### 3. Create a profile and install packages

```sh
mere profile create test
mere install -p test python
```

This fetches Python and its dependencies from the Mere repository, verifies
signatures, places everything in the content-addressed store at `/mere/store`,
and realizes the profile.

### 4. Try it out

```sh
mere shell -p test
python3 --version
```

`mere shell` drops you into an interactive shell with the profile's packages
available. Type `exit` to return to your host environment.

### 5. Explore

```sh
# search for packages
mere search python

# install more packages
mere install -p test busybox curl git

# see which package versions are active
mere profile packages
mere profile packages -p test

# see why a package is installed
mere why -p test zlib-ng

# describe a package and whether it is installed
mere info curl

# see each generation of a profile and what it changed
mere history -p test

# undo the last change to a profile, or return to a given generation
mere rollback -p test --dry-run
mere rollback -p test 3

# inspect the store
ls /mere/store/

# store maintenance
mere store clean --dry-run
mere store verify

# check that the system profile's executables find every symbol they need
mere store verify --runtime -p system
```

`--runtime` verifies profiles and also reads each dynamic executable in a
generation's `bin`, `sbin`, `usr/bin` and `usr/sbin`, following the
libraries it loads at startup as the loader would, to find symbols it needs
that none of them export, including data an executable copies from a
library at startup. A library upgrade that keeps its SONAME but drops a
symbol shows up this way. A symbol required at a GNU symbol version the
library does not export it at is reported too; musl binds by name alone,
so that does not stop a start, but it says the program was built against
another release of the library. For the system profile it checks every retained
generation, and for a named profile its active one. Nothing is run. The
findings are advisory and listed apart from the issues: they do not change
the exit status, and with `--json` they are in the report's `runtime`.

It is a static approximation of musl's loader for an ordinary exec. Plugins,
`LD_LIBRARY_PATH` and the loader's path file are not modelled, nor is the
loader's reuse of an already loaded library by name, and finding every
symbol says nothing about ABI compatibility. With `--root`, links into
`/mere` are followed under that root, but other absolute links are not.
Entries on a filesystem that does not report file types are not listed. It reads little-endian
ELF64 with section headers; it has been tried on x86-64, and also accepts
AArch64. A file it cannot read is reported as not checked.

## Project environments

A `profile.kdl` in a project directory describes the packages the project
needs. `mere shell` in that directory enters an environment built from it:

```kdl
profile {
    package "make" constraint=">=4"
    package "busybox"
}
```

Entries without an exact artifact follow the repository, so the environment
picks up newer packages as they are published. To fix the environment, lock the
file: `mere profile lock` writes the exact artifacts into it while keeping what
each entry asks for, and the locked file is what you commit. Only the package
entries change; comments and the rest of the file stay as you wrote them. `mere profile lock
--update` moves a locked file to the newest packages its entries allow, and the
change shows up as a diff of that one file.

## Alternate roots

`--root PATH` (or `MERE_ROOT`) selects the physical storage root. Configuration,
the store, and profiles live under `PATH/mere/`. For example, a profile stored
under `/tmp/mere-test` can be entered with:

```sh
mere --root /tmp/mere-test shell -p test
```

This assumes the alternate root is configured and the `test` profile already has
packages installed. Use the same `--root` when configuring, installing into, or
inspecting that root.

Profile links deliberately target `/mere/store/...`, including when an alternate
root is selected. Builds and `mere shell` bind-mount `PATH/mere` at `/mere` inside
their synthetic filesystem root, so those links resolve against the selected
store. Embedding the host's storage path in the links would make them depend on
that path being available inside the build environment.

An alternate-root profile is therefore not a directly usable host `PATH` tree.
From the host, its links may appear broken, or resolve against a different store
already mounted at `/mere`. Enter it through `mere shell` to use the selected
store and profile together. This requires the namespace, ID-mapping, and mount
permissions used by Mere's environment setup. If those are unavailable, storage
operations such as installation, profile inspection, and store verification can
still be used, subject to their own permissions and prerequisites; standard
isolated builds and profile shells cannot.

### Future considerations

Direct host use of alternate-root profiles remains an open design question.
Concrete user needs should guide whether Mere adds such a workflow and how it
would preserve consistent package paths across host, shell, and build contexts.
This is not currently a supported mode or a committed feature.

## Service Management

On a native Mere system, `mere` provides integrated service management as
top-level commands. The active provider is selected in `/mere/config.kdl`;
s6-rc and dinit both have lifecycle and introspection adapters.

```kdl
settings {
    init-provider "dinit" // or "s6-rc"
}
```

```sh
mere status              # show all services with status
mere status nginx        # detailed view for a service
mere enable nginx        # add to boot set
mere start nginx         # bring up now
mere stop nginx          # bring down now
mere restart nginx       # stop and start
mere reload nginx        # signal config reload
mere disable nginx       # remove from boot set
mere logs nginx          # view service logs
```

Recipe service declarations are normalized into `.mere/meta.kdl` and carried
in packages independently of the target init provider. During system profile
realization, dinit materializes the configured package-owned service files
under `/usr/share/dinit.d`; `/etc/dinit.d` remains administrator-owned.
Provider-specific build-time service artifacts are retained temporarily for
backward compatibility while profile reconciliation is completed. `mere
enable/disable` change boot intent only; `mere start/stop` operate on live
state only.

## Building from Source

Requires [Zig](https://ziglang.org/) 0.17. The build system automatically
fetches and builds all C library dependencies (zstd, libarchive, sqlite3).
Host prerequisites: musl, LLVM and cmake.

```sh
zig build
zig build test
```

## Status

Pre-release. The core package manager is functional and manages a real Mere
Linux system, but the CLI surface and some subsystems are still stabilizing.

## Documentation

- [Specification Details](docs/design/specification-details.md) — full system specification
- [Recipe Specification](docs/design/recipe_spec.md) — guide to writing build recipes
- [Service Management](docs/design/service-management.md) — service architecture, s6-rc, and dinit integration
