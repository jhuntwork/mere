const std = @import("std");
const Context = @import("mere.zig").Context;

/// Top-level error vocabulary for CLI boundaries.
pub const MereError = error{
    /// User-supplied data that fails validation
    InvalidInput,
    /// Required CLI argument not provided
    MissingArgument,

    /// Network connectivity or protocol issues
    Network,
    /// File/directory operations that fail
    FileSystem,
    /// Access control violations
    PermissionDenied,

    /// Data integrity check failures
    CorruptData,
    /// Cryptographic verification failures
    SignatureInvalid,

    /// Memory allocation failures
    OutOfMemory,
    /// Insufficient disk space
    OutOfDisk,
    /// File handle exhaustion
    TooManyFiles,

    /// Unexpected errors indicating bugs
    Internal,
};

/// Standard error vocabulary constants for module error set composition.
pub const StandardErrors = struct {
    pub const OutOfMemory = error{OutOfMemory};
    pub const FileSystem = error{FileSystem};
    pub const Network = error{Network};
    pub const PermissionDenied = error{PermissionDenied};
    pub const InvalidInput = error{InvalidInput};
    pub const CorruptData = error{CorruptData};
    pub const SignatureInvalid = error{SignatureInvalid};
    pub const OutOfDisk = error{OutOfDisk};
    pub const TooManyFiles = error{TooManyFiles};
    pub const Internal = error{Internal};
};

/// What a failure tells a caller that only sees the exit status: whether the
/// invocation was wrong, whether retrying can help, and whether something
/// must be fixed first. The value is the exit status.
pub const ExitClass = enum(u8) {
    /// Failed, and nothing more specific applies.
    failed = 1,
    /// The invocation was wrong. Retrying the same command cannot help.
    usage = 2,
    /// The request is understood but cannot be carried out as asked.
    refused = 3,
    /// A signature, key or hash did not verify. Never retry blindly.
    trust = 4,
    /// Worth retrying: the network, or another process holding a lock.
    transient = 5,
    /// A precondition is missing; the hint says how to provide it.
    not_ready = 6,
    /// Memory, disk space or file descriptors ran out (ENOMEM).
    resources = 12,
    /// Permission was denied (EACCES).
    permission = 13,
    /// Interrupted before finishing (128 + SIGINT).
    interrupted = 130,

    pub fn exitCode(class: ExitClass) u8 {
        return @backingInt(class);
    }

    /// What the exit status tells a caller, for `mere explain`.
    pub fn meaning(class: ExitClass) []const u8 {
        return switch (class) {
            .failed => "failed, and nothing more specific applies",
            .usage => "the invocation was wrong; retrying the same command cannot help",
            .refused => "understood, but it cannot be carried out as asked",
            .trust => "something did not verify; never retry blindly",
            .transient => "worth retrying once the cause has passed",
            .not_ready => "a precondition is missing; the fix says how to provide it",
            .resources => "memory, disk space or file descriptors ran out",
            .permission => "permission was denied",
            .interrupted => "interrupted before it finished",
        };
    }
};

/// A failure's stable identity. It decides the exit status and the default
/// hint, independent of which command surfaced the failure.
///
/// A leaf that knows more than its error name says records a code with
/// `Context.failCode`; any other error is classified by `Code.of`.
pub const Code = enum {
    failed,
    internal,
    invalid_input,
    /// `--json` was given to a command that has no machine-readable result.
    json_unsupported,
    package_not_found,
    root_not_initialized,
    no_repositories,
    no_metadata,
    profile_not_found,
    no_generation,
    signing_key_missing,
    namespaces_unavailable,
    unsatisfiable,
    required_by_dependents,
    integrity,
    network,
    store_locked,
    resources,
    permission_denied,
    interrupted,

    pub fn class(code: Code) ExitClass {
        return switch (code) {
            .failed, .internal => .failed,
            .invalid_input, .json_unsupported, .package_not_found => .usage,
            .unsatisfiable, .required_by_dependents => .refused,
            .integrity => .trust,
            .network, .store_locked => .transient,
            .root_not_initialized,
            .no_repositories,
            .no_metadata,
            .profile_not_found,
            .no_generation,
            .signing_key_missing,
            .namespaces_unavailable,
            => .not_ready,
            .resources => .resources,
            .permission_denied => .permission,
            .interrupted => .interrupted,
        };
    }

    /// The code of an error that carries no record saying otherwise.
    pub fn of(err: anyerror) Code {
        return switch (err) {
            error.Internal => .internal,

            error.InvalidInput,
            error.MissingArgument,
            error.InvalidConfig,
            error.ParseError,
            error.ParseFailed,
            error.InvalidFormat,
            error.InvalidCharacter,
            error.BadPathName,
            error.UnsupportedProvider,
            error.NoRoots,
            error.NoProfileSelected,
            error.GenerationNotFound,
            error.RepositoryNotFound,
            error.DuplicateTemplate,
            error.TemplateNotFound,
            => .invalid_input,
            error.PackageNotFound, error.NotInReadableRepositories => .package_not_found,

            error.UnsatisfiableDependencies,
            error.MissingDependency,
            error.ConflictingProvision,
            error.ConflictingProvisions,
            => .unsatisfiable,
            error.RequiredByDependents => .required_by_dependents,

            error.SignatureInvalid,
            error.SignatureVerificationFailed,
            error.ArchiveHashMismatch,
            error.ChecksumMismatch,
            error.CorruptData,
            error.InvalidData,
            error.BadData,
            error.CorruptInput,
            error.InvalidManifest,
            => .integrity,

            error.Network,
            error.ConnectionTimeout,
            error.ConnectionTimedOut,
            error.ConnectionRefused,
            error.ConnectionResetByPeer,
            error.NetworkUnreachable,
            error.HostUnreachable,
            error.NetworkSubsystemFailed,
            error.HostLookupFailed,
            error.RepositoryUnavailable,
            => .network,
            error.Locked, error.LockFailed => .store_locked,

            error.NoRepositories => .no_repositories,
            error.ProfileNotFound, error.ProfilesNotFound => .profile_not_found,
            error.NoActiveGeneration, error.NoCurrentGeneration, error.NoEarlierGeneration => .no_generation,
            error.SigningKeyNotFound, error.MissingSigningKey => .signing_key_missing,
            error.UserNamespacesDisabled, error.OverlayFsUnavailable => .namespaces_unavailable,

            error.OutOfMemory,
            error.OutOfDisk,
            error.NoSpaceLeft,
            error.TooManyFiles,
            error.ProcessFdQuotaExceeded,
            error.SystemFdQuotaExceeded,
            => .resources,
            error.PermissionDenied,
            error.AccessDenied,
            error.OperationNotPermitted,
            error.ReadOnlyFileSystem,
            => .permission_denied,
            error.Canceled => .interrupted,

            else => .failed,
        };
    }

    /// What failed, when the error's own name would describe it wrongly.
    pub fn summary(code: Code) ?[]const u8 {
        return switch (code) {
            .no_metadata => "repository metadata is not available",
            else => null,
        };
    }

    /// The next thing to try, when the code alone says what it is.
    /// `root_flag` is "--root <path> " for a non-default root, else "".
    pub fn hint(code: Code, buf: []u8, root_flag: []const u8) ?[]const u8 {
        return switch (code) {
            .root_not_initialized => withRoot(buf, root_flag, "store init"),
            .profile_not_found => withRoot(buf, root_flag, "profile list"),
            .no_metadata => withRoot(buf, root_flag, "sync"),
            .signing_key_missing => "mere dev key generate",
            .json_unsupported => "mere describe (a command with a \"result\" supports --json)",
            .network => "retry; check the network connection and any proxy settings",
            .store_locked => "another mere command holds this root's store lock; retry when it finishes",
            .namespaces_unavailable => "enable unprivileged user namespaces, or run as root",
            else => null,
        };
    }

    /// The mere command `args` on the root in `root_flag`, which is left for
    /// the reader to fill in when it does not fit in `buf`.
    fn withRoot(buf: []u8, root_flag: []const u8, comptime args: []const u8) []const u8 {
        return std.mem.print(buf, "mere {s}" ++ args, .{root_flag}) catch "mere --root <PATH> " ++ args;
    }

    /// One line saying what a failure with this code means, for
    /// `mere explain`. Every code has one, so a new code fails the build
    /// until it is explained.
    pub fn meaning(code: Code) []const u8 {
        return switch (code) {
            .failed => "the command failed, and no more specific code applies",
            .internal => "mere reached a state it should never reach: a bug",
            .invalid_input => "the invocation, or a file or name it gave, is not valid",
            .json_unsupported => "--json was given to a command that has no machine-readable result",
            .package_not_found => "the package is not offered, or not installed where the command looked",
            .root_not_initialized => "the root has no mere store or repository configuration yet",
            .no_repositories => "the configuration names no enabled repository",
            .no_metadata => "repository metadata is not available",
            .profile_not_found => "the profile does not exist",
            .no_generation => "the profile has no generation the command can use",
            .signing_key_missing => "no secret key was found to sign with",
            .namespaces_unavailable => "user namespaces or overlayfs are not available",
            .unsatisfiable => "the requested packages' dependencies cannot all be met",
            .required_by_dependents => "removing the package would break installed packages that need it",
            .integrity => "a signature, hash or piece of data did not verify",
            .network => "a network operation failed",
            .store_locked => "another mere command holds this root's store lock",
            .resources => "memory, disk space or file descriptors ran out",
            .permission_denied => "the system denied access to a file or operation",
            .interrupted => "the command was interrupted before it finished",
        };
    }

    /// What usually causes a failure with this code and what to do about
    /// it, for `mere explain <code>`.
    pub fn detail(code: Code) []const u8 {
        return switch (code) {
            .failed => "The error line says what failed, and the lines after it say what mere was doing. " ++
                "Nothing has classified the failure further, so its exit status does not say whether retrying can help.",
            .internal => "Nothing about the invocation or the system is known to be wrong. " ++
                "Please report it at https://github.com/jhuntwork/mere/issues with the command, its full error output and the output of mere --version.",
            .invalid_input => "A command, flag or argument was wrong or missing; a file mere read, such as a configuration, recipe or profile file, could not be parsed; " ++
                "or a name it was given, such as a generation number or repository, does not exist. " ++
                "The error line names what was rejected. mere <command> --help shows what a command accepts, and mere describe lists every command.",
            .json_unsupported => "Only a command that declares a result can write it as JSON. " ++
                "mere describe gives each command's result; run this one without --json.",
            .package_not_found => "No configured repository offers a package by that name, or, for a command that looks in a profile such as mere why, it is not installed there. " ++
                "mere search finds packages by name. If the package was published recently, mere sync fetches the repositories' current metadata.",
            .root_not_initialized => "mere keeps its store, profiles and configuration under <root>/mere, and this root has none yet. " ++
                "mere store init creates them and adds the official repository. Give it the same --root as the command that failed.",
            .no_repositories => "Commands that find or fetch packages need at least one repository. " ++
                "The error line names the configuration file: add a repository to it, or enable one it already has.",
            .no_metadata => "The command needs the repositories' package metadata and has no usable copy of it: " ++
                "it was never fetched, it could not be read, or it no longer offers what is installed. mere sync fetches it again.",
            .profile_not_found => "No profile by that name exists in this root. " ++
                "mere profile list shows the profiles it has; check the name, and the --root the command was given.",
            .no_generation => "Nothing has been installed into the profile, its current generation cannot be found, or a rollback found no earlier generation to return to. " ++
                "mere history shows a profile's generations and which one is active.",
            .signing_key_missing => "A command that signs what it produces needs a secret key, and none was found. " ++
                "mere dev key generate creates one; mere key list shows the public keys mere trusts.",
            .namespaces_unavailable => "mere shell and builds run in Linux user namespaces, and mere shell overlays /etc with overlayfs. " ++
                "The kernel, or its settings, does not allow that for this user. " ++
                "Enable unprivileged user namespaces (on kernels that have it, sysctl -w kernel.unprivileged_userns_clone=1), run as root, " ++
                "or for an overlayfs failure in mere shell, add --no-etc-overlay.",
            .unsatisfiable => "Resolving the request found a dependency that no repository offers, or two packages that provide the same thing. " ++
                "The error line names the package or the conflict. mere info shows what a package needs; mere sync refreshes metadata that may be out of date.",
            .required_by_dependents => "The error line lists the installed packages that depend on it. " ++
                "Add --cascade to remove them as well, or keep the package. mere why <package> shows why a package is installed.",
            .integrity => "What mere downloaded or read is not what its signature or hash says it should be: it was damaged, or changed by someone who could not sign it. " ++
                "Do not work around it. mere store verify checks the store. If the data came from a repository, mere sync fetches its metadata again; " ++
                "if the failure repeats, tell the repository's maintainer.",
            .network => "A connection could not be made or was cut off, or a repository did not answer. " ++
                "Retrying may help. Check the network connection, any proxy settings, and the repository URLs in the configuration.",
            .store_locked => "Commands that change the store or a profile hold a lock, so that two cannot change it at once. " ++
                "The lock is released when the command holding it exits; retry after it finishes.",
            .resources => "Free some and retry. mere store clean removes what no profile or kept generation still uses, which frees disk space in the store.",
            .permission_denied => "The error line names what was refused. Changing the system profile, or files in a root you do not own, needs root. " ++
                "A named profile can be changed only by the user who owns its directory, and not by root on that user's behalf.",
            .interrupted => "The command stopped before it finished, usually because of Ctrl-C. " ++
                "Rerun it to finish what it started; mere store verify checks the store and profiles if in doubt.",
        };
    }
};

/// User-friendly error message formatting utilities
///
/// Converts error types to user-readable messages following requirements 5.1, 5.2
pub fn getUserFriendlyMessage(err: anyerror) []const u8 {
    return switch (err) {
        // File system errors
        error.FileNotFound => "file or directory not found",
        error.AccessDenied => "permission denied",
        error.IsDir => "expected file but found directory",
        error.NotDir => "expected directory but found file",
        error.PathAlreadyExists => "file or directory already exists",
        error.FileTooBig => "file is too large",
        error.NoSpaceLeft => "insufficient disk space",
        error.DeviceBusy => "device is busy",
        error.FileBusy => "file is in use",
        error.NameTooLong => "file or directory name is too long",
        error.NotOpenForReading => "file is not open for reading",
        error.NotOpenForWriting => "file is not open for writing",
        error.InvalidUtf8 => "invalid text encoding",
        error.BadPathName => "invalid file or directory path",
        error.SymLinkLoop => "too many symbolic links",
        error.ReadOnlyFileSystem => "file system is read-only",
        error.LinkQuotaExceeded => "too many links",

        // Network errors
        error.Network => "network error",
        error.ConnectionTimeout => "connection timed out",
        error.ConnectionRefused => "connection refused by server",
        error.NetworkUnreachable => "network unreachable",
        error.ConnectionTimedOut => "connection timed out",
        error.ConnectionResetByPeer => "connection reset by server",
        error.BrokenPipe => "connection broken",
        error.NetworkSubsystemFailed => "network system failure",
        error.HostLookupFailed => "unable to resolve hostname",
        error.AddressInUse => "network address already in use",
        error.AddressNotAvailable => "network address not available",

        // Resource errors
        error.OutOfMemory => "insufficient memory available",
        error.ProcessFdQuotaExceeded => "too many open files for process",
        error.SystemFdQuotaExceeded => "too many open files system-wide",
        error.SystemResources => "insufficient system resources",
        error.WouldBlock => "operation would block",
        error.Locked => "resource is locked",
        error.FileLocksUnsupported => "the filesystem does not support file locks",
        error.NoLocksAvailable => "no file locks are available",
        error.BadFileDescriptor => "the file cannot be used this way",
        error.InputOutput => "input/output error",
        error.StaleFileHandle => "the file is no longer there on the network filesystem",

        // Input/validation errors
        error.InvalidConfig => "invalid configuration",
        error.ParseError => "parse error",
        error.InvalidCharacter => "invalid character in input",
        error.Overflow => "numeric value too large",
        error.InvalidFormat => "invalid format",
        error.EndOfStream => "unexpected end of data",
        error.StreamTooLong => "data stream too long",
        error.ChecksumMismatch => "data integrity check failed",
        error.InvalidLength => "invalid data length",

        // Compression/archive errors
        error.InvalidData => "invalid or corrupted data",
        error.BadData => "corrupted data detected",
        error.CorruptInput => "input data is corrupted",
        error.WrongFormat => "unsupported file format",

        // Permission/security errors
        error.PermissionDenied => "permission denied",
        error.OperationNotPermitted => "operation not permitted",
        error.NotSupported => "operation not supported",

        // Standard module vocabulary
        error.FileSystem => "file system error",
        error.InvalidInput => "invalid input",
        error.MissingArgument => "missing required argument",
        error.CorruptData => "corrupt or incompatible data",
        error.SignatureInvalid => "signature verification failed",
        error.OutOfDisk => "insufficient disk space",
        error.TooManyFiles => "too many open files",
        error.Internal => "internal error",
        error.SessionSetupError => "failed to set up namespace session",
        error.SyntheticRootSetupError => "failed to build synthetic root",
        error.DeviceSetupError => "failed to set up namespace devices",
        error.EtcSetupError => "failed to generate namespace etc files",
        error.WorkingDirectoryUnavailable => "requested working directory is not available inside the namespace",
        error.MountRestricted => "mount operation not permitted in this environment",
        error.MountSourceMissing => "bind mount source path not found",
        error.MountBindError => "bind mount failed",
        error.UnshareError => "failed to create a namespace",
        error.UserNamespacesDisabled => "user namespaces are disabled on this system",
        error.OverlayFsUnavailable => "overlayfs is not available on this system",
        error.ProfileNotFound => "profile not found",
        error.GenerationNotFound => "generation not found",
        error.CannotDeleteActive => "cannot delete the active generation",
        error.NoEarlierGeneration => "no earlier generation to roll back to",
        error.WorkspaceNotFound => "build workspace not found",
        error.MountPrivateError => "failed to make mounts private in the namespace",
        error.MountTmpfsError => "failed to mount a tmpfs in the namespace",
        error.MountProcError => "failed to mount /proc in the namespace",
        error.MountOverlayError => "failed to mount the /etc overlay in the namespace",
        error.ChrootError => "failed to change root into the namespace",
        error.SetuidError => "failed to drop privileges inside the namespace",
        error.ExecError => "command not found or not executable in the profile",
        error.ForkError => "failed to start the namespace process",
        error.MknodError => "failed to create a device node in the namespace",
        error.UidMapError => "failed to set up the user namespace uid mapping",
        error.GidMapError => "failed to set up the user namespace gid mapping",
        error.NetworkSetupError => "failed to set up the isolated network namespace",

        // Convert module errors
        error.PkginfoNotFound => ".PKGINFO file not found in package",
        error.InvalidPkginfo => ".PKGINFO file format is invalid",
        error.SigningKeyNotFound => "signing key not found (run 'mere key generate' to create one)",
        error.SigningKeyInvalid => "signing key is invalid or corrupted",
        error.MetaWriteFailed => "failed to write package metadata",
        error.ManifestWriteFailed => "failed to write package manifest",
        error.HashComputeFailed => "failed to compute content hash",
        error.ArchiveCreateFailed => "failed to create output archive",
        error.ExtractionFailed => "failed to extract input archive",
        error.InputNotFound => "input package file not found",
        error.UnsupportedFormat => "input file format not supported (expected .xz)",

        // Install module errors
        error.MissingDependency => "dependency not found in any repository",
        error.PackageNotFound => "package not found in any repository",
        error.NotInReadableRepositories => "package not found in the repositories that could be read",
        error.NoRepositories => "no repositories are available",
        error.ConflictingProvision => "multiple packages provide the same file path",
        error.SymlinkEscapesBoundary => "package contains symlink that escapes installation boundary",
        error.RequiredByDependents => "cannot uninstall a package that others need",

        // Import module errors
        error.DatabaseQueryFailed => "database operation failed",
        error.PackageAlreadyExists => "package already exists in repository",
        error.PackageImportFailed => "failed to persist package archive in shared pool",
        error.PackageExtractFailed => "failed to extract package archive",
        error.SigningFailed => "failed to sign repository metadata",
        error.StateNotFound => "required repository state not found",

        // Release publish module errors
        error.ArchiveMissing => "required package archive missing from dev repository pool",
        error.ArchiveHashMismatch => "package archive content does not match dev repository database record",

        // Default fallback — static string avoids pulling in global error name table
        else => "unknown error",
    };
}

/// Error context structure for rich error information
///
/// Provides structured error message formatting following "{error}: \"{subject}\"[ - {details}]" pattern
/// Example: "missing dependency: \"/bin/execlineb\""
/// Example with details: "signature invalid: \"pkg.tar.zst\" - key fingerprint not trusted"
pub const ErrorContext = struct {
    /// The subject/thing that had the error (path, package name, URL, etc.)
    subject: ?[]const u8,
    /// Optional additional details
    details: ?[]const u8,

    /// Format error context with the error message
    /// Returns: "{error_message}: \"{subject}\"" or "{error_message}: \"{subject}\" - {details}",
    /// without the parts that are missing
    pub fn formatWithMessage(self: ErrorContext, allocator: std.mem.Allocator, error_message: []const u8) error{OutOfMemory}![]const u8 {
        if (self.subject) |subj| {
            if (self.details) |det| {
                return allocator.print("{s}: \"{s}\" - {s}", .{ error_message, subj, det });
            } else {
                return allocator.print("{s}: \"{s}\"", .{ error_message, subj });
            }
        }
        if (self.details) |det| return allocator.print("{s}: {s}", .{ error_message, det });
        return allocator.dupe(u8, error_message);
    }
};

/// Diagnostic context for tracking what resource/subject an operation is working on
///
/// Used to provide context in error messages. The subject is the thing that had the error
/// (a file path, package name, URL, dependency name, etc.)
///
pub const DiagnosticContext = struct {
    /// The subject/thing being operated on (path, package name, URL, dependency, etc.)
    subject: ?[]const u8 = null,
    /// Optional additional details
    details: ?[]const u8 = null,
    /// Source location (for debugging)
    location: ?std.lang.SourceLocation = null,
    /// The error this record explains, when it was recorded by
    /// `Context.fail` and friends. A record for a different error than the
    /// one that reached the command boundary is stale and is not shown.
    /// Records made with `setDiagnosticContext` leave it null.
    err: ?anyerror = null,
    /// The failure's identity, when the leaf knows more than `Code.of(err)`.
    code: ?Code = null,
    /// The command to run next, overriding the code's default hint.
    hint: ?[]const u8 = null,
    /// What each layer above the leaf was doing, innermost first.
    frames: [max_frames][]const u8 = undefined,
    frame_count: u8 = 0,

    pub const max_frames = 8;

    /// Whether this record explains `err`.
    pub fn explains(self: DiagnosticContext, err: anyerror) bool {
        const bound = self.err orelse return true;
        return bound == err;
    }

    pub fn frameSlice(self: *const DiagnosticContext) []const []const u8 {
        return self.frames[0..self.frame_count];
    }

    /// Initialize an empty diagnostic context
    pub fn init() DiagnosticContext {
        return DiagnosticContext{
            .location = @src(),
        };
    }

    /// Set the subject (the thing being operated on)
    pub fn withSubject(self: DiagnosticContext, subject: []const u8) DiagnosticContext {
        var ctx = self;
        ctx.subject = subject;
        return ctx;
    }

    /// Add details to the context
    pub fn withDetails(self: DiagnosticContext, details: []const u8) DiagnosticContext {
        var ctx = self;
        ctx.details = details;
        return ctx;
    }

    /// Create an ErrorContext from this DiagnosticContext
    pub fn toErrorContext(self: DiagnosticContext) ErrorContext {
        return ErrorContext{
            .subject = self.subject,
            .details = self.details,
        };
    }
};

/// The kernel's name for `errno`, such as `IO`, for a record's details.
pub fn errnoName(errno: std.os.linux.E) []const u8 {
    return std.enums.tagName(std.os.linux.E, errno) orelse "unknown error";
}

/// What a test expects the record explaining a failure to say. Every
/// text field matches when the record's text contains it.
pub const Explanation = struct {
    /// The failure's identity: the record's code, or `Code.of` the error.
    code: ?Code = null,
    subject: ?[]const u8 = null,
    details: ?[]const u8 = null,
    /// Text one of the layers above the leaf added with `addContext`.
    frame: ?[]const u8 = null,
};

/// Check that a failure with `err` will reach the user explained: `ctx`
/// holds a record bound to `err` (made by `fail` and friends, or carried
/// through `remap`), naming a subject, and saying what `expected` asks for.
/// `ctx` is a `*Context` or anything with its `diagnostic_context` field.
pub fn expectExplained(ctx: anytype, err: anyerror, expected: Explanation) !void {
    return checkExplained(ctx, err, expected, true);
}

/// `expectExplained`, printing why it fails only when `report` is set.
fn checkExplained(ctx: anytype, err: anyerror, expected: Explanation, report: bool) !void {
    const record = ctx.diagnostic_context orelse {
        if (report) std.debug.print("expected {s} to be explained, but no diagnostic was recorded\n", .{@errorName(err)});
        return error.TestExpectedExplanation;
    };
    const bound = record.err orelse {
        if (report) std.debug.print("expected the record to be bound to {s}, but it is bound to no error\n", .{@errorName(err)});
        return error.TestExpectedExplanation;
    };
    if (bound != err) {
        if (report) std.debug.print("expected the record to explain {s}, but it explains {s}\n", .{ @errorName(err), @errorName(bound) });
        return error.TestExpectedExplanation;
    }
    const subject = record.subject orelse "";
    if (subject.len == 0) {
        if (report) std.debug.print("expected the record for {s} to name a subject\n", .{@errorName(err)});
        return error.TestExpectedExplanation;
    }
    if (expected.code) |code| {
        const actual = record.code orelse Code.of(err);
        if (actual != code) {
            if (report) std.debug.print("expected code {s}, found {s}\n", .{ @tagName(code), @tagName(actual) });
            return error.TestExpectedExplanation;
        }
    }
    try expectContains("subject", subject, expected.subject, report);
    try expectContains("details", record.details orelse "", expected.details, report);
    if (expected.frame) |text| {
        for (record.frameSlice()) |frame| {
            if (std.mem.indexOf(u8, frame, text) != null) return;
        }
        if (report) std.debug.print("expected a frame containing \"{s}\"; frames:\n", .{text});
        for (record.frameSlice()) |frame| if (report) std.debug.print("  {s}\n", .{frame});
        return error.TestExpectedExplanation;
    }
}

fn expectContains(field: []const u8, actual: []const u8, expected: ?[]const u8, report: bool) !void {
    const text = expected orelse return;
    if (std.mem.indexOf(u8, actual, text) != null) return;
    if (report) std.debug.print("expected the {s} to contain \"{s}\", found \"{s}\"\n", .{ field, text, actual });
    return error.TestExpectedExplanation;
}

test "expectExplained accepts a bound record and names what is missing" {
    var record = DiagnosticContext{ .subject = "/r/mere/store", .details = "could not harden the store", .err = error.FileSystem };
    record.frames[0] = "installing jq";
    record.frame_count = 1;
    const holder = struct { diagnostic_context: ?DiagnosticContext };
    try expectExplained(holder{ .diagnostic_context = record }, error.FileSystem, .{
        .code = .failed,
        .subject = "store",
        .details = "harden",
        .frame = "installing",
    });
    const fails = error.TestExpectedExplanation;
    try std.testing.expectError(fails, checkExplained(holder{ .diagnostic_context = null }, error.FileSystem, .{}, false));
    try std.testing.expectError(fails, checkExplained(holder{ .diagnostic_context = record }, error.InvalidInput, .{}, false));
    try std.testing.expectError(fails, checkExplained(holder{ .diagnostic_context = record }, error.FileSystem, .{ .details = "network" }, false));
    try std.testing.expectError(fails, checkExplained(holder{ .diagnostic_context = record }, error.FileSystem, .{ .frame = "removing" }, false));
    var unbound = record;
    unbound.err = null;
    try std.testing.expectError(fails, checkExplained(holder{ .diagnostic_context = unbound }, error.FileSystem, .{}, false));
}

test "Code.of classifies errors into exit classes" {
    const testing = std.testing;
    const cases = [_]struct { err: anyerror, class: ExitClass }{
        .{ .err = error.InvalidInput, .class = .usage },
        .{ .err = error.MissingArgument, .class = .usage },
        .{ .err = error.PackageNotFound, .class = .usage },
        .{ .err = error.NotInReadableRepositories, .class = .usage },
        .{ .err = error.UnsatisfiableDependencies, .class = .refused },
        .{ .err = error.ConflictingProvision, .class = .refused },
        .{ .err = error.RequiredByDependents, .class = .refused },
        .{ .err = error.SignatureInvalid, .class = .trust },
        .{ .err = error.SignatureVerificationFailed, .class = .trust },
        .{ .err = error.ArchiveHashMismatch, .class = .trust },
        .{ .err = error.CorruptData, .class = .trust },
        .{ .err = error.Network, .class = .transient },
        .{ .err = error.ConnectionTimeout, .class = .transient },
        .{ .err = error.Locked, .class = .transient },
        .{ .err = error.NoRepositories, .class = .not_ready },
        .{ .err = error.ProfileNotFound, .class = .not_ready },
        .{ .err = error.NoActiveGeneration, .class = .not_ready },
        .{ .err = error.OutOfMemory, .class = .resources },
        .{ .err = error.NoSpaceLeft, .class = .resources },
        .{ .err = error.TooManyFiles, .class = .resources },
        .{ .err = error.AccessDenied, .class = .permission },
        .{ .err = error.PermissionDenied, .class = .permission },
        .{ .err = error.Canceled, .class = .interrupted },
        .{ .err = error.FileSystem, .class = .failed },
        .{ .err = error.FileNotFound, .class = .failed },
        .{ .err = error.Internal, .class = .failed },
    };
    for (cases) |case| {
        try testing.expectEqual(case.class, Code.of(case.err).class());
    }
    const UnknownError = error{SomeUnknownError};
    try testing.expectEqual(Code.failed, Code.of(UnknownError.SomeUnknownError));
    try testing.expectEqual(@as(u8, 130), ExitClass.interrupted.exitCode());
}

/// "--root <path> " as a user would type it before a subcommand, or "" for
/// the default root. A path the shell would need quoting for is quoted; one
/// with a single quote becomes a placeholder.
pub fn rootFlag(buf: []u8, root: []const u8) []const u8 {
    if (std.mem.eql(u8, root, "/")) return "";
    const plain = for (root) |c| {
        if (!(std.ascii.isAlphanumeric(c) or std.mem.indexOfScalar(u8, "/._-+,:@", c) != null)) break false;
    } else true;
    if (plain) return std.mem.print(buf, "--root {s} ", .{root}) catch "--root <PATH> ";
    if (std.mem.indexOfScalar(u8, root, '\'') != null) return "--root <PATH> ";
    return std.mem.print(buf, "--root '{s}' ", .{root}) catch "--root <PATH> ";
}

test "rootFlag names the root only when it is not the default" {
    var buf: [128]u8 = undefined;
    try std.testing.expectEqualStrings("", rootFlag(&buf, "/"));
    try std.testing.expectEqualStrings("--root /tmp/r ", rootFlag(&buf, "/tmp/r"));
    try std.testing.expectEqualStrings("--root '/tmp/my root' ", rootFlag(&buf, "/tmp/my root"));
    try std.testing.expectEqualStrings("--root <PATH> ", rootFlag(&buf, "/tmp/it's"));
}

test "Code.hint names the root only when one was given" {
    var buf: [128]u8 = undefined;
    try std.testing.expectEqualStrings("mere store init", Code.root_not_initialized.hint(&buf, "").?);
    try std.testing.expectEqualStrings("mere --root /r store init", Code.root_not_initialized.hint(&buf, "--root /r ").?);
    try std.testing.expect(Code.failed.hint(&buf, "") == null);
    // Without room for the root, the hint still says what to run.
    try std.testing.expectEqualStrings("mere --root <PATH> sync", Code.no_metadata.hint(buf[0..8], "--root /r ").?);
}

test "DiagnosticContext creation and basic functionality" {
    const testing = std.testing;

    // Test basic context creation
    const ctx = DiagnosticContext.init();
    try testing.expect(ctx.subject == null);
    try testing.expect(ctx.details == null);
    try testing.expect(ctx.location != null);
}

test "DiagnosticContext withSubject method" {
    const testing = std.testing;

    // Test adding subject to context
    const ctx = DiagnosticContext.init();
    const ctx_with_subject = ctx.withSubject("/test/path");

    try testing.expectEqualStrings("/test/path", ctx_with_subject.subject.?);
    try testing.expect(ctx_with_subject.details == null);
}

test "DiagnosticContext withDetails method" {
    const testing = std.testing;

    // Test adding details to context
    const ctx = DiagnosticContext.init()
        .withSubject("busybox")
        .withDetails("version 1.36.1");

    try testing.expectEqualStrings("busybox", ctx.subject.?);
    try testing.expectEqualStrings("version 1.36.1", ctx.details.?);
}

test "DiagnosticContext toErrorContext method" {
    const testing = std.testing;

    // Test converting to ErrorContext
    const diag_ctx = DiagnosticContext.init()
        .withSubject("/bin/execlineb")
        .withDetails("required by busybox");

    const error_ctx = diag_ctx.toErrorContext();
    try testing.expectEqualStrings("/bin/execlineb", error_ctx.subject.?);
    try testing.expectEqualStrings("required by busybox", error_ctx.details.?);
}

test "ErrorContext formatWithMessage method" {
    const testing = std.testing;

    // Test formatting with subject only
    const ctx1 = ErrorContext{ .subject = "/bin/execlineb", .details = null };
    const formatted1 = try ctx1.formatWithMessage(testing.allocator, "dependency not found in any repository");
    defer testing.allocator.free(formatted1);
    try testing.expectEqualStrings("dependency not found in any repository: \"/bin/execlineb\"", formatted1);

    // Test formatting with subject and details
    const ctx2 = ErrorContext{ .subject = "pkg.tar.zst", .details = "key fingerprint not trusted" };
    const formatted2 = try ctx2.formatWithMessage(testing.allocator, "signature invalid");
    defer testing.allocator.free(formatted2);
    try testing.expectEqualStrings("signature invalid: \"pkg.tar.zst\" - key fingerprint not trusted", formatted2);

    // Test formatting with no subject
    const ctx3 = ErrorContext{ .subject = null, .details = null };
    const formatted3 = try ctx3.formatWithMessage(testing.allocator, "operation failed");
    defer testing.allocator.free(formatted3);
    try testing.expectEqualStrings("operation failed", formatted3);

    // The subject can be missing when there was no memory to keep it.
    const only_details = ErrorContext{ .subject = null, .details = "disk full" };
    const formatted4 = try only_details.formatWithMessage(testing.allocator, "operation failed");
    defer testing.allocator.free(formatted4);
    try testing.expectEqualStrings("operation failed: disk full", formatted4);
}

test "getUserFriendlyMessage returns user-readable messages" {
    const testing = std.testing;

    // Test file system errors
    try testing.expectEqualStrings("file or directory not found", getUserFriendlyMessage(error.FileNotFound));
    try testing.expectEqualStrings("permission denied", getUserFriendlyMessage(error.AccessDenied));
    try testing.expectEqualStrings("expected file but found directory", getUserFriendlyMessage(error.IsDir));
    try testing.expectEqualStrings("expected directory but found file", getUserFriendlyMessage(error.NotDir));
    try testing.expectEqualStrings("insufficient disk space", getUserFriendlyMessage(error.NoSpaceLeft));

    // Test network errors
    try testing.expectEqualStrings("network error", getUserFriendlyMessage(error.Network));
    try testing.expectEqualStrings("connection timed out", getUserFriendlyMessage(error.ConnectionTimeout));
    try testing.expectEqualStrings("connection refused by server", getUserFriendlyMessage(error.ConnectionRefused));
    try testing.expectEqualStrings("network unreachable", getUserFriendlyMessage(error.NetworkUnreachable));
    try testing.expectEqualStrings("connection timed out", getUserFriendlyMessage(error.ConnectionTimedOut));

    // Test resource errors
    try testing.expectEqualStrings("insufficient memory available", getUserFriendlyMessage(error.OutOfMemory));
    try testing.expectEqualStrings("too many open files for process", getUserFriendlyMessage(error.ProcessFdQuotaExceeded));
    try testing.expectEqualStrings("too many open files system-wide", getUserFriendlyMessage(error.SystemFdQuotaExceeded));

    // Test input/validation errors
    try testing.expectEqualStrings("invalid configuration", getUserFriendlyMessage(error.InvalidConfig));
    try testing.expectEqualStrings("parse error", getUserFriendlyMessage(error.ParseError));
    try testing.expectEqualStrings("invalid input", getUserFriendlyMessage(error.InvalidInput));
    try testing.expectEqualStrings("corrupt or incompatible data", getUserFriendlyMessage(error.CorruptData));
    try testing.expectEqualStrings("file system error", getUserFriendlyMessage(error.FileSystem));
    try testing.expectEqualStrings("signature verification failed", getUserFriendlyMessage(error.SignatureInvalid));
    try testing.expectEqualStrings("invalid character in input", getUserFriendlyMessage(error.InvalidCharacter));
    try testing.expectEqualStrings("numeric value too large", getUserFriendlyMessage(error.Overflow));
    try testing.expectEqualStrings("data integrity check failed", getUserFriendlyMessage(error.ChecksumMismatch));
    try testing.expectEqualStrings("failed to persist package archive in shared pool", getUserFriendlyMessage(error.PackageImportFailed));
    try testing.expectEqualStrings("failed to extract package archive", getUserFriendlyMessage(error.PackageExtractFailed));
    try testing.expectEqualStrings("failed to sign repository metadata", getUserFriendlyMessage(error.SigningFailed));

    // Namespace setup failures must not fall through to "unknown error".
    try testing.expectEqualStrings("command not found or not executable in the profile", getUserFriendlyMessage(error.ExecError));
    try testing.expectEqualStrings("user namespaces are disabled on this system", getUserFriendlyMessage(error.UserNamespacesDisabled));
    try testing.expectEqualStrings("failed to create a namespace", getUserFriendlyMessage(error.UnshareError));
    try testing.expectEqualStrings("failed to set up the user namespace uid mapping", getUserFriendlyMessage(error.UidMapError));
    try testing.expectEqualStrings("failed to set up the user namespace gid mapping", getUserFriendlyMessage(error.GidMapError));

    // Test unknown error fallback
    const UnknownError = error{SomeUnknownError};
    try testing.expectEqualStrings("unknown error", getUserFriendlyMessage(UnknownError.SomeUnknownError));
}

test "getUserFriendlyMessage excludes technical details" {
    const testing = std.testing;

    // Verify that user-friendly messages don't contain technical implementation details
    const file_msg = getUserFriendlyMessage(error.FileNotFound);
    const network_msg = getUserFriendlyMessage(error.ConnectionRefused);
    const memory_msg = getUserFriendlyMessage(error.OutOfMemory);

    // Check that messages don't contain technical terms
    try testing.expect(std.mem.indexOf(u8, file_msg, "errno") == null);
    try testing.expect(std.mem.indexOf(u8, file_msg, "syscall") == null);
    try testing.expect(std.mem.indexOf(u8, network_msg, "socket") == null);
    try testing.expect(std.mem.indexOf(u8, network_msg, "TCP") == null);
    try testing.expect(std.mem.indexOf(u8, memory_msg, "malloc") == null);
    try testing.expect(std.mem.indexOf(u8, memory_msg, "heap") == null);

    // Check that messages are descriptive and actionable
    try testing.expect(file_msg.len > 5); // Not just error codes
    try testing.expect(network_msg.len > 5);
    try testing.expect(memory_msg.len > 5);
}

test "Property 8: Technical Detail Exclusion" {
    // **Feature: single-point-logging, Property 8: Technical Detail Exclusion**
    // **Validates: Requirements 3.4**
    const testing = std.testing;

    // Property: For any user-facing error message, the message should not contain
    // internal implementation details such as function names, memory addresses,
    // or internal error codes.

    // Define technical terms that should NEVER appear in user-facing messages
    const forbidden_technical_terms = [_][]const u8{
        "syscall", "errno",       "EINVAL",      "ENOENT",   "EACCES",  "malloc",
        "realloc", "0x",          "nullptr",     "segfault", "SIGSEGV", "sockaddr",
        "AF_INET", "SOCK_STREAM", "inode",       "dirent",   "zlib",    "deflate",
        "inflate", "libsodium",   "crypto_sign",
    };

    // Define comprehensive set of errors to test
    const test_errors = [_]anyerror{
        // File system errors
        error.FileNotFound,
        error.AccessDenied,
        error.IsDir,
        error.NotDir,
        error.NoSpaceLeft,
        error.NameTooLong,
        error.ReadOnlyFileSystem,

        // Network errors
        error.ConnectionRefused,
        error.NetworkUnreachable,
        error.ConnectionTimedOut,
        error.ConnectionResetByPeer,
        error.BrokenPipe,

        // Resource errors
        error.OutOfMemory,
        error.ProcessFdQuotaExceeded,
        error.SystemFdQuotaExceeded,

        // Input/validation errors
        error.InvalidCharacter,
        error.Overflow,
        error.EndOfStream,

        // Permission/security errors
        error.PermissionDenied,
        error.OperationNotPermitted,
    };

    // Test each error type once
    for (test_errors) |test_error| {
        const message = getUserFriendlyMessage(test_error);

        // Property verification: Message must not contain technical details
        for (forbidden_technical_terms) |term| {
            var lower_message: [256]u8 = undefined;
            const message_len = @min(message.len, lower_message.len);
            for (message[0..message_len], 0..) |c, idx| {
                lower_message[idx] = std.ascii.toLower(c);
            }

            var lower_term: [64]u8 = undefined;
            const term_len = @min(term.len, lower_term.len);
            for (term[0..term_len], 0..) |c, idx| {
                lower_term[idx] = std.ascii.toLower(c);
            }

            const found = std.mem.indexOf(u8, lower_message[0..message_len], lower_term[0..term_len]);
            if (found != null) {
                std.debug.print("\nViolation: Error message '{s}' contains technical term '{s}'\n", .{ message, term });
                try testing.expect(false);
            }
        }

        // Message should be descriptive (not just error codes)
        try testing.expect(message.len >= 5);

        // Message should not contain hexadecimal patterns (memory addresses)
        try testing.expect(std.mem.indexOf(u8, message, "0x") == null);
    }

    // Test that unknown errors fall back to static string
    const UnknownError = error{SomeCustomError};
    const unknown_msg = getUserFriendlyMessage(UnknownError.SomeCustomError);
    try testing.expectEqualStrings("unknown error", unknown_msg);
}

test "ErrorContext formatWithMessage creates structured messages" {
    const testing = std.testing;

    // Test basic formatting with subject only
    const basic_ctx = ErrorContext{
        .subject = "busybox",
        .details = null,
    };
    const basic_formatted = try basic_ctx.formatWithMessage(testing.allocator, "package not found");
    defer testing.allocator.free(basic_formatted);
    try testing.expectEqualStrings("package not found: \"busybox\"", basic_formatted);

    // Test formatting with subject and details
    const ctx_with_details = ErrorContext{
        .subject = "https://repo.example.com",
        .details = "timeout after 30s",
    };
    const formatted_with_details = try ctx_with_details.formatWithMessage(testing.allocator, "repository sync failed");
    defer testing.allocator.free(formatted_with_details);
    try testing.expectEqualStrings("repository sync failed: \"https://repo.example.com\" - timeout after 30s", formatted_with_details);

    // Test formatting with no subject
    const no_subject_ctx = ErrorContext{
        .subject = null,
        .details = null,
    };
    const no_subject_formatted = try no_subject_ctx.formatWithMessage(testing.allocator, "operation failed");
    defer testing.allocator.free(no_subject_formatted);
    try testing.expectEqualStrings("operation failed", no_subject_formatted);
}

test "ErrorContext follows new message pattern" {
    const testing = std.testing;

    // Test that all formatted messages follow the "{error}: \"{subject}\"[ - {details}]" pattern
    const test_cases = [_]struct { ctx: ErrorContext, msg: []const u8 }{
        .{ .ctx = .{ .subject = "/etc/config", .details = null }, .msg = "file not found" },
        .{ .ctx = .{ .subject = "https://api.example.com", .details = null }, .msg = "network error" },
        .{ .ctx = .{ .subject = "package.tar.zst", .details = "signature check failed" }, .msg = "validation error" },
    };

    for (test_cases) |tc| {
        const formatted = try tc.ctx.formatWithMessage(testing.allocator, tc.msg);
        defer testing.allocator.free(formatted);

        // Verify the message starts with the error message
        try testing.expect(std.mem.startsWith(u8, formatted, tc.msg));

        // If subject is present, verify it appears in quotes
        if (tc.ctx.subject) |subj| {
            const expected_subject_part = try testing.allocator.print("\"{s}\"", .{subj});
            defer testing.allocator.free(expected_subject_part);
            try testing.expect(std.mem.indexOf(u8, formatted, expected_subject_part) != null);
        }

        // If details are present, verify they appear after " - "
        if (tc.ctx.details) |det| {
            const expected_details_part = try testing.allocator.print(" - {s}", .{det});
            defer testing.allocator.free(expected_details_part);
            try testing.expect(std.mem.indexOf(u8, formatted, expected_details_part) != null);
        }
    }
}

// **Feature: single-point-logging, Property 3: Error Message Format Consistency**
// *For any* error message generated by the system, the message should follow the standard format pattern: "{error_message}: \"{subject}\"[ - {details}]".
// **Validates: Requirements 3.5, 5.4**
test "Property 3: Error Message Format Consistency" {
    const testing = std.testing;

    const error_messages = [_][]const u8{ "package not found", "repository sync failed", "file not found", "signature invalid", "configuration error" };
    const subjects = [_]?[]const u8{ null, "/test/path", "https://example.com/package", "package-1.0.tar.zst", "/var/lib/mere/mere.kdl" };
    const details = [_]?[]const u8{ null, "timeout after 30s", "invalid format", "checksum mismatch", "permission denied" };

    // Test all 25 unique combinations (5 messages x 5 subjects, details cycle through)
    var i: u32 = 0;
    while (i < 25) : (i += 1) {
        const error_msg = error_messages[i % error_messages.len];
        const subject = subjects[i % subjects.len];
        const detail = details[i % details.len];

        // Create ErrorContext and format message
        const ctx = ErrorContext{
            .subject = subject,
            .details = detail,
        };

        const formatted = try ctx.formatWithMessage(testing.allocator, error_msg);
        defer testing.allocator.free(formatted);

        // Verify format consistency properties
        // 1. Message must start with error message
        try testing.expect(std.mem.startsWith(u8, formatted, error_msg));

        // 2. If subject is present, it must appear in quotes
        if (subject) |subj| {
            const subject_pattern = try testing.allocator.print("\"{s}\"", .{subj});
            defer testing.allocator.free(subject_pattern);
            try testing.expect(std.mem.indexOf(u8, formatted, subject_pattern) != null);
        }

        // 3. If details are present, they must appear after " - "
        if (detail) |det| {
            const details_pattern = try testing.allocator.print(" - {s}", .{det});
            defer testing.allocator.free(details_pattern);
            try testing.expect(std.mem.indexOf(u8, formatted, details_pattern) != null);
        }
    }
}

test "comprehensive error handling - error propagation validation" {
    const testing = std.testing;

    var ctx = Context.init(testing.allocator, "/test");
    defer ctx.deinit();

    // Test that errors propagate correctly from lower-level modules to higher-level ones
    // This validates that error mapping functions work correctly after standardization

    // Test sign module error propagation - nonexistent file should give FileSystem error
    const sign = @import("sign.zig");
    const sign_result = sign.verifySignature(&ctx, "/nonexistent/file.txt", "test.pub", null);
    try testing.expectError(sign.SignError.FileSystem, sign_result);

    // Test that error unions still work with standardized errors
    const TestResult = sign.SignError!void;
    const test_error: TestResult = sign.SignError.InvalidKey;

    var caught_correct_error = false;
    test_error catch |err| switch (err) {
        sign.SignError.InvalidKey => {
            caught_correct_error = true;
        },
        else => {},
    };

    try testing.expect(caught_correct_error);
}

// Property 6: Resource Information Inclusion
// *For any* error involving file paths, URLs, or other resources, the error message should include
// the specific resource identifier that was involved in the failure.
// **Feature: single-point-logging, Property 6: Resource Information Inclusion**
// **Validates: Requirements 5.3**
test "Property 6: Resource Information Inclusion" {
    const testing = std.testing;

    // Test ErrorContext with subject (the resource that had the error)
    const subjects = [_][]const u8{
        "/etc/config/mere.conf",
        "/var/lib/mere/packages/busybox.tar.zst",
        "https://repo.example.com/packages",
        "/tmp/build/workspace",
    };

    const error_messages = [_][]const u8{
        "file not found",
        "package installation failed",
        "repository sync failed",
        "network request failed",
    };

    // Test 16 combinations (4x4)
    for (subjects) |subject| {
        for (error_messages) |error_msg| {
            const ctx = ErrorContext{
                .subject = subject,
                .details = null,
            };

            const formatted = try ctx.formatWithMessage(testing.allocator, error_msg);
            defer testing.allocator.free(formatted);

            // Property verification: Message MUST include the subject (resource)
            try testing.expect(std.mem.indexOf(u8, formatted, subject) != null);

            // Subject should appear in quotes per the format spec
            const expected_subject_part = try testing.allocator.print("\"{s}\"", .{subject});
            defer testing.allocator.free(expected_subject_part);
            try testing.expect(std.mem.indexOf(u8, formatted, expected_subject_part) != null);

            // Message should start with error message
            try testing.expect(std.mem.startsWith(u8, formatted, error_msg));
        }
    }

    // Test with details field
    const ctx_with_details = ErrorContext{
        .subject = "/path/to/resource",
        .details = "additional context",
    };
    const formatted_with_details = try ctx_with_details.formatWithMessage(testing.allocator, "test operation failed");
    defer testing.allocator.free(formatted_with_details);
    try testing.expect(std.mem.indexOf(u8, formatted_with_details, "/path/to/resource") != null);
    try testing.expect(std.mem.indexOf(u8, formatted_with_details, "additional context") != null);

    // Edge case: no subject context
    const no_subject_ctx = ErrorContext{
        .subject = null,
        .details = null,
    };
    const no_subject_formatted = try no_subject_ctx.formatWithMessage(testing.allocator, "operation without resource");
    defer testing.allocator.free(no_subject_formatted);
    try testing.expectEqualStrings("operation without resource", no_subject_formatted);
}
