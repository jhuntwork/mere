const std = @import("std");
const mere = @import("mere.zig");
const Context = mere.Context;
const path = @import("path.zig");
const hash_mod = @import("hash.zig");
const errors = @import("errors.zig");
const ui = mere.ui;
const emit = mere.ui.emit;
const transport = @import("transfer.zig");

const default_timeout: u32 = 30;
const max_parallel_downloads: usize = 3;

/// Download operations error set
///
/// Standard Errors:
/// - OutOfMemory: Memory allocation failed during download operations
/// - FileSystem: File operations failed (writing downloaded content, cache access, etc.)
/// - PermissionDenied: Insufficient permissions for file operations
/// - InvalidInput: Invalid URL or download configuration
///
/// Download-Specific Errors:
/// - ConnectionTimeout: Network connection timed out during download
/// - SignatureVerificationFailed: Downloaded content signature verification failed
const Std = errors.StandardErrors;
pub const DownloadError = Std.OutOfMemory || Std.FileSystem || Std.PermissionDenied || Std.InvalidInput || Std.Network || error{
    ConnectionTimeout,
    SignatureVerificationFailed,
    DownloadTooLarge,
};

pub const TransferClient = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        download_file: *const fn (
            ptr: *anyopaque,
            ctx: *Context,
            url: [:0]const u8,
            dest_path: []const u8,
            options: DownloadOptions,
            download_id: u64,
            subject: ui.Subject,
        ) anyerror!u64,
    };

    pub fn downloadFile(
        self: TransferClient,
        ctx: *Context,
        url: [:0]const u8,
        dest_path: []const u8,
        options: DownloadOptions,
        download_id: u64,
        subject: ui.Subject,
    ) !u64 {
        return try self.vtable.download_file(self.ptr, ctx, url, dest_path, options, download_id, subject);
    }
};

/// Downloads over HTTP and HTTPS with `std.http.Client`, and copies `file://`
/// URLs from the local filesystem.
pub const HttpTransferClient = struct {
    ctx: *Context,
    http: std.http.Client,
    /// Owns the proxy settings, user agent and `no_proxy` value.
    arena: std.heap.ArenaAllocator,
    shared: transport.Shared,
    ca_loaded: bool = false,

    pub fn init(ctx: *Context, user_agent: [*:0]const u8) !*HttpTransferClient {
        const self = try ctx.allocator.create(HttpTransferClient);
        errdefer ctx.allocator.destroy(self);
        self.* = .{
            .ctx = ctx,
            // See withLibcResolver for why host names do not go through std.
            .http = .{ .allocator = ctx.allocator, .io = transport.withLibcResolver(path.currentIo()) },
            .arena = .init(ctx.allocator),
            .shared = undefined,
        };
        errdefer {
            self.http.deinit();
            self.arena.deinit();
        }
        const arena = self.arena.allocator();

        // Proxies come from the environment, as libcurl took them:
        // http_proxy, https_proxy and all_proxy, and no_proxy for exceptions.
        var environ_map = std.process.Environ.Map.init(ctx.allocator);
        defer environ_map.deinit();
        var i: usize = 0;
        while (std.c.environ[i]) |entry| : (i += 1) {
            const kv = std.mem.span(entry);
            const sep = std.mem.indexOfScalar(u8, kv, '=') orelse continue;
            try environ_map.put(kv[0..sep], kv[sep + 1 ..]);
        }
        self.http.initDefaultProxies(arena, &environ_map) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            else => return ctx.failFmt(error.InvalidInput, "proxy", "invalid proxy URL in http_proxy, https_proxy or all_proxy: {s}", .{@errorName(err)}),
        };
        const no_proxy = environ_map.get("no_proxy") orelse environ_map.get("NO_PROXY");
        self.shared = .{
            .http = &self.http,
            .user_agent = try arena.dupe(u8, std.mem.span(user_agent)),
            .no_proxy = if (no_proxy) |value| try arena.dupe(u8, value) else null,
        };
        return self;
    }

    /// Free all resources associated with the client.
    pub fn cleanupFn(_: *Context, data: *anyopaque) void {
        const self = @as(*HttpTransferClient, @ptrCast(@alignCast(data)));
        self.http.deinit();
        self.arena.deinit();
        self.ctx.allocator.destroy(self);
    }

    /// Load the system CA certificates before any network transfer; a failure
    /// is recorded for `subject`.
    ///
    /// std 0.17's client loads them only when its first request is HTTPS, and
    /// crashes (null `now`) when an HTTP URL redirects to HTTPS on a client
    /// that has not loaded them yet. Loading them here, before any request,
    /// avoids that. Remove once std loads them on the redirect path too.
    fn ensureCaCertificates(self: *HttpTransferClient, ctx: *Context, subject: []const u8) !void {
        if (self.ca_loaded) return;
        const io = path.currentIo();
        const now = std.Io.Clock.real.now(io);
        self.http.ca_bundle.rescan(self.http.allocator, io, now) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            error.Canceled => |e| return ctx.fail(e, subject, "download canceled"),
            else => return ctx.failFmt(error.Network, subject, "failed to load the system CA certificates: {s}", .{@errorName(err)}),
        };
        self.http.now = now;
        self.ca_loaded = true;
    }

    fn transferOptions(options: DownloadOptions) transport.Options {
        return .{
            .stall_seconds = options.timeout,
            .total_seconds = options.total_timeout_seconds,
            .max_bytes = options.max_bytes,
            .https_only = options.https_only,
        };
    }

    fn downloadFileFn(
        ptr: *anyopaque,
        ctx: *Context,
        url: [:0]const u8,
        dest_path: []const u8,
        options: DownloadOptions,
        download_id: u64,
        subject: ui.Subject,
    ) anyerror!u64 {
        const self: *HttpTransferClient = @ptrCast(@alignCast(ptr));

        ctx.setDiagnosticContext(url, null);

        var dest_buf: [std.fs.max_path_bytes]u8 = undefined;
        const dest_abs = path.resolveToAbsolutePath(dest_path, &dest_buf) catch |err| {
            return ctx.fail(err, dest_path, "failed to resolve destination path");
        };
        ctx.debug("downloading file from {s} to {s}", .{ url, dest_abs });

        const temp_path = try ctx.allocator.print("{s}.part", .{dest_abs});
        defer ctx.allocator.free(temp_path);

        const dest_exists = try fileIsThere(ctx, dest_abs);
        const temp_exists = try fileIsThere(ctx, temp_path);
        if (options.expected_hash) |expected| {
            try checkExpectedHash(ctx, url, expected);
            if (temp_exists and try hashMatches(ctx, temp_path, expected)) {
                ctx.debug("partial download already matches expected hash; skipping network transfer", .{});
                return moveIntoPlace(ctx, url, temp_path, dest_abs, dest_exists, options);
            }
        }

        const partial = try openPartial(ctx, url, temp_path, temp_exists, options);
        defer partial.file.close(path.currentIo());
        if (partial.size > 0) {
            emit.logFmtSeverity(ctx, null, .info, "resuming download from byte position {d}", .{partial.size});
        }

        try self.runTransfer(ctx, partial.file, temp_path, url, options, partial.size, download_id, subject);
        try verifyHash(ctx, url, temp_path, options);
        const size = try moveIntoPlace(ctx, url, temp_path, dest_abs, dest_exists, options);
        ctx.debug("download completed successfully", .{});
        return size;
    }

    fn runTransfer(
        self: *HttpTransferClient,
        ctx: *Context,
        file: std.Io.File,
        temp_path: []const u8,
        url: [:0]const u8,
        options: DownloadOptions,
        initial_size: u64,
        download_id: u64,
        subject: ui.Subject,
    ) !void {
        if (!std.mem.startsWith(u8, url, "file://")) {
            try self.ensureCaCertificates(ctx, url);
        }
        var t: transport.Transfer = .{
            .shared = &self.shared,
            .url = url,
            .file = file,
            .initial_size = initial_size,
            .options = transferOptions(options),
        };
        var transfers = [_]*transport.Transfer{&t};
        var observer: SingleObserver = .{ .ctx = ctx, .download_id = download_id, .subject = subject };
        transport.supervise(path.currentIo(), &transfers, 1, &observer) catch |err| {
            return ctx.fail(err, url, "download canceled");
        };
        if (transferFailure(ctx, url, temp_path, &t, options.max_bytes)) |err| return err;
    }

    pub fn client(self: *HttpTransferClient) TransferClient {
        return .{
            .ptr = self,
            .vtable = &.{
                .download_file = downloadFileFn,
            },
        };
    }
};

/// Options for configuring a download operation
pub const DownloadOptions = struct {
    /// Stall timeout in seconds (used for connect timeout and low-speed timeout).
    timeout: u32 = default_timeout,
    /// Optional wall-clock cap for the whole transfer.
    total_timeout_seconds: ?u32 = null,
    /// Reject data before writing beyond this size.
    max_bytes: ?u64 = null,
    /// Restrict both the initial request and redirects to HTTPS.
    https_only: bool = false,
    expected_hash: ?[]const u8 = null,
    force: bool = false,
    allow_resume: bool = true,
};

pub const BatchDownloadRequest = struct {
    url: [:0]const u8,
    dest_path: []const u8,
    options: DownloadOptions = .{},
};

/// Record the diagnostics for a finished transfer into `temp_path` and return
/// its error, or null if it succeeded.
fn transferFailure(ctx: *Context, subject: []const u8, temp_path: []const u8, t: *const transport.Transfer, max_bytes: ?u64) ?DownloadError {
    switch (t.failure) {
        .none => return null,
        .timeout => return ctx.fail(error.ConnectionTimeout, subject, "connection timeout or stalled transfer"),
        .too_large => return ctx.failFmt(error.DownloadTooLarge, subject, "download exceeds the {d}-byte limit", .{max_bytes orelse 0}),
        .http_status => return ctx.failFmt(error.Network, subject, "HTTP {d}", .{t.status}),
        .source_file => return fileFailure(ctx, t.cause, subject, "read the source file"),
        .destination_file => return fileFailure(ctx, t.cause, temp_path, "write the download"),
        .other => return ctx.fail(error.Network, subject, t.detail()),
    }
}

/// Progress events for one download. Called by `transport.supervise`.
const SingleObserver = struct {
    ctx: *Context,
    download_id: u64,
    subject: ui.Subject,
    last_emitted: u64 = 0,

    pub fn progress(o: *SingleObserver, _: usize, t: *transport.Transfer) void {
        const current = t.bytes_now.load(.monotonic);
        if (current == o.last_emitted) return;
        o.last_emitted = current;
        const total = t.bytes_total.load(.monotonic);
        emit.downloadProgress(o.ctx, o.download_id, o.subject, current, if (total > 0) total else null);
    }

    pub fn finished(_: *SingleObserver, _: usize, _: *transport.Transfer) void {}
};

const MultiDownloadSession = struct {
    download_id: u64,
    subject: ui.Subject,
    file: std.Io.File,
    temp_path: []u8,
    dest_abs: []u8,
    dest_exists: bool,
    options: DownloadOptions,
    file_open: bool = true,
    xfer: transport.Transfer,
};

/// Record why a step on `file_path` failed, with the system error's name, and
/// return the download error for it.
fn fileFailure(ctx: *Context, failure: anyerror, file_path: []const u8, comptime step: []const u8) DownloadError {
    const to: DownloadError = switch (failure) {
        error.OutOfMemory => return error.OutOfMemory,
        error.AccessDenied, error.PermissionDenied, error.ReadOnlyFileSystem => error.PermissionDenied,
        else => error.FileSystem,
    };
    return ctx.failFmt(to, file_path, "failed to " ++ step ++ ": {s}", .{@errorName(failure)});
}

/// Whether `file_path` exists. Only a missing file is an answer of no: one
/// that cannot be examined is a failure.
fn fileIsThere(ctx: *Context, file_path: []const u8) DownloadError!bool {
    std.Io.Dir.accessAbsolute(path.currentIo(), file_path, .{}) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return fileFailure(ctx, err, file_path, "examine the file"),
    };
    return true;
}

/// Refuse an expected hash that is not hex, before anything is transferred.
fn checkExpectedHash(ctx: *Context, url: []const u8, expected: []const u8) DownloadError!void {
    var digest: [std.crypto.hash.Blake3.digest_length]u8 = undefined;
    const valid = if (std.fmt.hexToBytes(&digest, expected)) |bytes| bytes.len == digest.len else |_| false;
    if (!valid) return ctx.failFmt(
        error.InvalidInput,
        url,
        "invalid expected hash: must be 64 lowercase hex chars (blake3), got length={d}",
        .{expected.len},
    );
}

/// The hash of a downloaded file, owned by the caller.
fn hashDownload(ctx: *Context, temp_path: []const u8) DownloadError![]const u8 {
    // calculateFileHash records the system error's name without binding it to
    // the error it returns, so an older record must not be taken for it.
    ctx.diagnostic_context = null;
    return hash_mod.calculateFileHash(ctx, temp_path) catch |err| {
        const to: DownloadError = switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.PermissionDenied => error.PermissionDenied,
            else => error.FileSystem,
        };
        const reason = ctx.getDiagnosticContext().details orelse @errorName(err);
        return ctx.failFmt(to, temp_path, "failed to hash the download: {s}", .{reason});
    };
}

fn hashMatches(ctx: *Context, temp_path: []const u8, expected: []const u8) DownloadError!bool {
    const actual = try hashDownload(ctx, temp_path);
    defer ctx.allocator.free(actual);
    return std.ascii.eqlIgnoreCase(actual, expected);
}

/// Fail unless the finished download has the hash `options` asks for, if any.
fn verifyHash(ctx: *Context, url: []const u8, temp_path: []const u8, options: DownloadOptions) DownloadError!void {
    const expected = options.expected_hash orelse return;
    const actual = try hashDownload(ctx, temp_path);
    defer ctx.allocator.free(actual);
    if (std.ascii.eqlIgnoreCase(actual, expected)) return;
    return ctx.failFmt(error.SignatureVerificationFailed, url, "blake3 mismatch; expected={s} actual={s}", .{ expected, actual });
}

/// The file a download is written to, positioned after the `size` bytes an
/// earlier attempt left in it.
const Partial = struct {
    file: std.Io.File,
    size: u64,
};

fn openPartial(ctx: *Context, url: []const u8, temp_path: []const u8, temp_exists: bool, options: DownloadOptions) DownloadError!Partial {
    const io = path.currentIo();
    if (options.allow_resume and temp_exists) {
        const file = std.Io.Dir.openFileAbsolute(io, temp_path, .{ .mode = .read_write }) catch |err|
            return fileFailure(ctx, err, temp_path, "open the partial download");
        errdefer file.close(io);
        const size = (file.stat(io) catch |err| return fileFailure(ctx, err, temp_path, "read the partial download's size")).size;
        try checkSize(ctx, url, size, options);
        var writer = std.Io.File.Writer.initStreaming(file, io, &.{});
        writer.seekTo(size) catch |err| return fileFailure(ctx, err, temp_path, "seek in the partial download");
        return .{ .file = file, .size = size };
    }
    const file = std.Io.Dir.createFileAbsolute(io, temp_path, .{ .read = true, .truncate = true }) catch |err|
        return fileFailure(ctx, err, temp_path, "create the download file");
    return .{ .file = file, .size = 0 };
}

fn checkSize(ctx: *Context, url: []const u8, size: u64, options: DownloadOptions) DownloadError!void {
    const max_bytes = options.max_bytes orelse return;
    if (size > max_bytes) return ctx.failFmt(error.DownloadTooLarge, url, "download exceeds the {d}-byte limit", .{max_bytes});
}

/// Rename a finished download to its destination, unless a file is already
/// there and `options` does not say to replace it. Returns the size.
fn moveIntoPlace(ctx: *Context, url: []const u8, temp_path: []const u8, dest_abs: []const u8, dest_exists: bool, options: DownloadOptions) DownloadError!u64 {
    const io = path.currentIo();
    const stat = std.Io.Dir.cwd().statFile(io, temp_path, .{}) catch |err|
        return fileFailure(ctx, err, temp_path, "read the download's size");
    try checkSize(ctx, url, stat.size, options);
    if (!dest_exists or options.force) {
        std.Io.Dir.renameAbsolute(temp_path, dest_abs, io) catch |err|
            return fileFailure(ctx, err, dest_abs, "move the download into place");
    }
    return stat.size;
}

pub fn downloadBatch(
    client: TransferClient,
    ctx: *Context,
    requests: []const BatchDownloadRequest,
) !void {
    if (requests.len == 0) return;
    var has_constrained_transfer = false;
    for (requests) |req| {
        if (req.options.https_only or req.options.max_bytes != null or req.options.total_timeout_seconds != null) {
            has_constrained_transfer = true;
            break;
        }
    }
    if (requests.len == 1 or has_constrained_transfer or client.vtable.download_file != HttpTransferClient.downloadFileFn) {
        for (requests) |req| {
            try downloadFile(client, ctx, req.url, req.dest_path, req.options);
        }
        return;
    }
    const http_client: *HttpTransferClient = @ptrCast(@alignCast(client.ptr));

    var sessions = try ctx.allocator.alloc(MultiDownloadSession, requests.len);
    defer ctx.allocator.free(sessions);
    var session_count: usize = 0;

    defer {
        for (sessions[0..session_count]) |*session| {
            if (session.file_open) {
                session.file.close(path.currentIo());
                session.file_open = false;
            }
            ctx.allocator.free(session.temp_path);
            ctx.allocator.free(session.dest_abs);
        }
    }

    for (requests) |req| {
        if (!path.isValidInputPath(req.dest_path)) {
            return ctx.fail(error.InvalidInput, req.dest_path, "invalid destination path");
        }
        if (!isValidUrl(req.url)) {
            return ctx.fail(error.InvalidInput, req.url, "invalid url");
        }

        var dest_buf: [std.fs.max_path_bytes]u8 = undefined;
        const dest_abs_resolved = path.resolveToAbsolutePath(req.dest_path, &dest_buf) catch |err| {
            return ctx.fail(err, req.dest_path, "failed to resolve destination path");
        };
        const dest_abs = try ctx.allocator.dupe(u8, dest_abs_resolved);
        errdefer ctx.allocator.free(dest_abs);

        const temp_path = try ctx.allocator.print("{s}.part", .{dest_abs});
        errdefer ctx.allocator.free(temp_path);

        const subject = ui.Subject{ .url = std.mem.sliceTo(req.url, 0), .path = dest_abs };
        const download_id = ctx.nextEventId();
        emit.downloadQueued(ctx, download_id, subject);
        errdefer emit.downloadError(ctx, download_id, subject);

        const dest_exists = try fileIsThere(ctx, dest_abs);
        const temp_exists = try fileIsThere(ctx, temp_path);
        if (req.options.expected_hash) |expected| {
            try checkExpectedHash(ctx, req.url, expected);
            if (temp_exists and try hashMatches(ctx, temp_path, expected)) {
                const size = try moveIntoPlace(ctx, req.url, temp_path, dest_abs, dest_exists, req.options);
                emit.downloadComplete(ctx, download_id, subject, size);
                ctx.allocator.free(temp_path);
                ctx.allocator.free(dest_abs);
                continue;
            }
        }

        const partial = try openPartial(ctx, req.url, temp_path, temp_exists, req.options);
        sessions[session_count] = .{
            .download_id = download_id,
            .subject = subject,
            .file = partial.file,
            .temp_path = temp_path,
            .dest_abs = dest_abs,
            .dest_exists = dest_exists,
            .options = req.options,
            .xfer = .{
                .shared = &http_client.shared,
                .url = req.url,
                .file = partial.file,
                .initial_size = partial.size,
                .options = HttpTransferClient.transferOptions(req.options),
            },
        };
        session_count += 1;
    }

    if (session_count == 0) return;

    const transfers = try ctx.allocator.alloc(*transport.Transfer, session_count);
    defer ctx.allocator.free(transfers);
    var needs_ca = false;
    for (sessions[0..session_count], transfers) |*session, *t| {
        t.* = &session.xfer;
        if (!std.mem.startsWith(u8, session.xfer.url, "file://")) needs_ca = true;
    }
    if (needs_ca) {
        try http_client.ensureCaCertificates(ctx, "download batch");
    }

    var observer: BatchObserver = .{ .ctx = ctx, .sessions = sessions[0..session_count] };
    defer observer.deinit();
    transport.supervise(path.currentIo(), transfers, max_parallel_downloads, &observer) catch |err| {
        return ctx.fail(err, "download batch", "downloads canceled");
    };

    return observer.result();
}

/// Progress events and per-download completion for `downloadBatch`. Called
/// by `transport.supervise` on the calling thread.
const BatchObserver = struct {
    ctx: *Context,
    sessions: []MultiDownloadSession,
    first_error: ?DownloadError = null,
    /// What `first_error` is about, in the context's diagnostic arena.
    first_subject: []const u8 = "",
    /// "<file>: <reason>" for each failed download.
    failures: std.ArrayList([]const u8) = .empty,
    last_emitted: [max_parallel_downloads]struct { index: usize, bytes: u64 } = @splat(.{ .index = std.math.maxInt(usize), .bytes = 0 }),

    fn deinit(o: *BatchObserver) void {
        for (o.failures.items) |line| o.ctx.allocator.free(line);
        o.failures.deinit(o.ctx.allocator);
    }

    pub fn progress(o: *BatchObserver, index: usize, t: *transport.Transfer) void {
        const current = t.bytes_now.load(.monotonic);
        const slot = &o.last_emitted[index % max_parallel_downloads];
        if (slot.index == index and slot.bytes == current) return;
        slot.* = .{ .index = index, .bytes = current };
        const total = t.bytes_total.load(.monotonic);
        const session = &o.sessions[index];
        emit.downloadProgress(o.ctx, session.download_id, session.subject, current, if (total > 0) total else null);
    }

    pub fn finished(o: *BatchObserver, index: usize, t: *transport.Transfer) void {
        const session = &o.sessions[index];
        if (session.file_open) {
            session.file.close(path.currentIo());
            session.file_open = false;
        }
        if (complete(o.ctx, session, t)) |size| {
            emit.downloadComplete(o.ctx, session.download_id, session.subject, size);
        } else |err| {
            o.addFailure(session, err);
            emit.downloadError(o.ctx, session.download_id, session.subject);
        }
    }

    fn complete(ctx: *Context, session: *const MultiDownloadSession, t: *const transport.Transfer) DownloadError!u64 {
        const url = session.xfer.url;
        if (transferFailure(ctx, url, session.temp_path, t, session.options.max_bytes)) |err| return err;
        try verifyHash(ctx, url, session.temp_path, session.options);
        return moveIntoPlace(ctx, url, session.temp_path, session.dest_abs, session.dest_exists, session.options);
    }

    /// Keep what the record says about `err`: the next download may replace it.
    fn addFailure(o: *BatchObserver, session: *const MultiDownloadSession, err: DownloadError) void {
        const allocator = o.ctx.allocator;
        if (o.first_error == null) {
            o.first_error = err;
            o.first_subject = o.ctx.getDiagnosticContext().subject orelse session.dest_abs;
        }
        const line = allocator.print("{s}: {s}", .{ std.fs.path.basename(session.dest_abs), o.ctx.reasonFor(err) }) catch |failure| {
            o.first_error = failure;
            return;
        };
        o.failures.append(allocator, line) catch |failure| {
            allocator.free(line);
            o.first_error = failure;
        };
    }

    /// The first download's error, if any failed, explained with the reason
    /// each one failed.
    fn result(o: *const BatchObserver) DownloadError!void {
        const err = o.first_error orelse return;
        if (err == error.OutOfMemory) return err;
        const reasons = try std.mem.join(o.ctx.allocator, "; ", o.failures.items);
        defer o.ctx.allocator.free(reasons);
        return o.ctx.fail(err, o.first_subject, reasons);
    }
};

/// Download a file from a URL to a local path
/// Errors:
///   - InvalidConfig: When destination path is invalid
///   - InvalidArgument: When URL is invalid
///   - FileNotFound: When file cannot be created or accessed
///   - FileAccessDenied: When destination cannot be written
///   - SystemError: When download operation fails
///   - ConnectionTimeout: When the connection times out
///   - SignatureVerificationFailed: When hash verification fails
pub fn downloadFile(
    client: TransferClient,
    ctx: *Context,
    url: [:0]const u8,
    dest_path: []const u8,
    options: DownloadOptions,
) anyerror!void {
    if (!path.isValidInputPath(dest_path)) {
        return ctx.fail(error.InvalidInput, dest_path, "invalid destination path");
    }

    if (!isValidUrl(url)) {
        return ctx.fail(error.InvalidInput, url, "invalid url");
    }

    if (options.https_only and !std.mem.startsWith(u8, std.mem.sliceTo(url, 0), "https://")) {
        return ctx.fail(error.InvalidInput, url, "HTTPS is required for this download");
    }

    ctx.setDiagnosticContext(url, null);
    const url_slice = std.mem.sliceTo(url, 0);
    const download_id = ctx.nextEventId();
    const subject = ui.Subject{ .url = url_slice, .path = dest_path };
    emit.downloadQueued(ctx, download_id, subject);
    errdefer emit.downloadError(ctx, download_id, subject);
    const final_bytes_total = try client.downloadFile(ctx, url, dest_path, options, download_id, subject);
    emit.downloadComplete(ctx, download_id, subject, final_bytes_total);
}
pub fn isValidUrl(url: []const u8) bool {
    if (url.len == 0) return false;
    // Spaces and control bytes must be percent-encoded.
    for (url) |byte| if (byte <= ' ' or byte == 0x7f) return false;
    const uri = std.Uri.parse(url) catch return false;
    if (std.ascii.eqlIgnoreCase(uri.scheme, "file")) return true;
    const host = uri.host orelse return false;
    return !host.isEmpty();
}

test "downloadFile returns error for empty destination path" {
    var ctx = Context.init(std.testing.allocator, null);
    defer ctx.deinit();
    const dummy_client = TransferClient{
        .ptr = undefined,
        .vtable = undefined,
    };
    const opts = DownloadOptions{};
    try std.testing.expectError(error.InvalidInput, downloadFile(dummy_client, &ctx, "http://example.com/file", "", opts));
}

test "downloadFile returns error for destination path with null byte" {
    var ctx = Context.init(std.testing.allocator, null);
    defer ctx.deinit();
    const dummy_client = TransferClient{
        .ptr = undefined,
        .vtable = undefined,
    };
    const opts = DownloadOptions{};
    const bad_path = "\x00";
    try std.testing.expectError(error.InvalidInput, downloadFile(dummy_client, &ctx, "http://example.com/file", bad_path, opts));
}

test "downloadFile emits download events" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const ctx = &test_env.ctx;

    const TestCounts = struct {
        queued: usize = 0,
        progress: usize = 0,
        complete: usize = 0,
        err: usize = 0,
    };
    const TestEmitter = struct {
        emitter: ui.Emitter,
        counts: *TestCounts,

        fn init(counts: *TestCounts) @This() {
            var self = @This(){
                .emitter = undefined,
                .counts = counts,
            };
            self.emitter = .{ .emitFn = onEmit };
            return self;
        }

        fn onEmit(emitter: *ui.Emitter, event: ui.Event) void {
            const self: *@This() = @fieldParentPtr("emitter", emitter);
            switch (event.kind) {
                .download_queued => self.counts.queued += 1,
                .download_progress => self.counts.progress += 1,
                .download_complete => self.counts.complete += 1,
                .download_error => self.counts.err += 1,
                else => {},
            }
        }
    };

    var counts = TestCounts{};
    var test_emitter = TestEmitter.init(&counts);
    ctx.setEmitter(&test_emitter.emitter);

    var client = th.DummyClient.init(ctx.allocator);
    defer client.deinit();
    try client.set("http://example.com/file", "hello world");

    const transfer = TransferClient{
        .ptr = &client,
        .vtable = &.{ .download_file = th.dummy_download_file },
    };

    const dest_path = try std.fs.path.join(ctx.allocator, &.{ test_env.path, "download.txt" });
    defer ctx.allocator.free(dest_path);

    try downloadFile(transfer, ctx, "http://example.com/file", dest_path, DownloadOptions{});

    try std.testing.expectEqual(@as(usize, 1), counts.queued);
    try std.testing.expectEqual(@as(usize, 0), counts.progress);
    try std.testing.expectEqual(@as(usize, 1), counts.complete);
    try std.testing.expectEqual(@as(usize, 0), counts.err);
}

test "downloadFile does not append duplicate bytes when partial file exists for remote URL" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const ctx = &test_env.ctx;

    var client = th.DummyClient.init(ctx.allocator);
    defer client.deinit();
    try client.set("http://example.com/file", "abcdef");

    const transfer = TransferClient{
        .ptr = &client,
        .vtable = &.{ .download_file = th.dummy_download_file },
    };

    const dest_path = try std.fs.path.join(ctx.allocator, &.{ test_env.path, "resume-remote.txt" });
    defer ctx.allocator.free(dest_path);
    const part_path = try ctx.allocator.print("{s}.part", .{dest_path});
    defer ctx.allocator.free(part_path);

    {
        const f = try path.makePathAndOpenFile(part_path);
        defer f.close(path.currentIo());
        try f.writeStreamingAll(path.currentIo(), "abc");
    }

    try downloadFile(transfer, ctx, "http://example.com/file", dest_path, DownloadOptions{ .allow_resume = true });

    const content = try std.Io.Dir.readFileAlloc(std.Io.Dir.cwd(), path.currentIo(), dest_path, ctx.allocator, .limited(1024));
    defer ctx.allocator.free(content);
    try std.testing.expectEqualStrings("abcdef", content);
}

test "downloadFile hash verification success and failure" {
    const testing = std.testing;
    const helpers = @import("test_helpers.zig");

    // Use the test_helpers createTestEnv for consistency
    var test_env = try helpers.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }
    const ctx = &test_env.ctx;

    var dummy = helpers.DummyClient.init(ctx.allocator);
    defer dummy.deinit();
    try dummy.set("http://example.com/file", "hello world");
    var vtable = TransferClient.VTable{ .download_file = helpers.dummy_download_file };
    const client = TransferClient{ .ptr = @ptrCast(&dummy), .vtable = &vtable };

    // Compute the correct hash for "hello world"
    var hasher = std.crypto.hash.Blake3.init(.{});
    hasher.update("hello world");
    var hash_result: [std.crypto.hash.Blake3.digest_length]u8 = undefined;
    hasher.final(hash_result[0..]);
    var hash_hex: [std.crypto.hash.Blake3.digest_length * 2]u8 = undefined;
    hash_hex = std.fmt.bytesToHex(hash_result[0..], .lower);

    // Create a temp file path using the test env's temp dir and path
    const rel_name = "test_download_hash.txt";
    // Touch the file in the temp dir to ensure the parent directory exists and permissions are correct
    // Touch the file and close it immediately to avoid unused value error
    {
        const file = try test_env.tmp.dir.createFile(path.currentIo(), rel_name, .{});
        file.close(path.currentIo());
    }
    const dest_path = try std.fs.path.join(std.testing.allocator, &.{ test_env.path, rel_name });
    defer std.testing.allocator.free(dest_path);

    // Ensure parent directory exists using makePathAndOpenDir
    const pathmod = @import("path.zig");
    const parent_dir = std.fs.path.dirname(dest_path) orelse ".";
    var dir = try pathmod.makePathAndOpenDir(parent_dir);
    defer dir.close(path.currentIo());

    // Success case: correct hash
    const opts = DownloadOptions{
        .expected_hash = hash_hex[0..],
        .force = true,
    };
    try downloadFile(client, ctx, "http://example.com/file", dest_path, opts);

    // Failure case: wrong hash
    var bad_hash = hash_hex;
    bad_hash[0] = if (bad_hash[0] == '0') '1' else '0';
    const opts_bad = DownloadOptions{
        .expected_hash = bad_hash[0..],
        .force = true,
    };
    try testing.expectError(error.SignatureVerificationFailed, downloadFile(client, ctx, "http://example.com/file", dest_path, opts_bad));

    // Clean up the file if it exists
    std.Io.Dir.deleteFileAbsolute(path.currentIo(), dest_path) catch {};
}

test "downloadFile works with file:// scheme using HttpTransferClient" {
    const helpers = @import("test_helpers.zig");
    var test_env = try helpers.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }
    const ctx = &test_env.ctx;

    // Create a source file
    const src_name = "curl_file_src.txt";
    const src_content = "curl file test content";
    const src_file_path = try std.fs.path.join(ctx.allocator, &.{ test_env.path, src_name });
    defer ctx.allocator.free(src_file_path);
    {
        const f = try path.makePathAndOpenFile(src_file_path);
        try f.writeStreamingAll(path.currentIo(), src_content);
        f.close(path.currentIo());
    }

    // Prepare destination path
    const dest_name = "curl_file_dest.txt";
    const dest_file_path = try std.fs.path.join(ctx.allocator, &.{ test_env.path, dest_name });
    defer ctx.allocator.free(dest_file_path);

    // Build file:// URL
    const url_buf = try ctx.allocator.printSentinel("file://{s}", .{src_file_path}, 0);
    defer ctx.allocator.free(url_buf);

    // Use HttpTransferClient to download
    var http_client = try HttpTransferClient.init(ctx, "mere");
    const client = http_client.client();
    try downloadFile(client, ctx, url_buf[0.. :0], dest_file_path, DownloadOptions{});

    // Verify destination file contents
    const downloaded = try std.Io.Dir.readFileAlloc(std.Io.Dir.cwd(), path.currentIo(), dest_file_path, ctx.allocator, .limited(1024));
    defer ctx.allocator.free(downloaded);
    try std.testing.expectEqualStrings(src_content, downloaded);

    // Cleanup HttpTransferClient to avoid memory leak
    HttpTransferClient.cleanupFn(ctx, http_client);
}

test "ensurePackageArchiveCached downloads and caches, then hits cache" {
    const th = @import("test_helpers.zig");
    const RepoCache = @import("repocache.zig").RepoCache;
    const Package = @import("package.zig").Package;
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }
    const ctx = &test_env.ctx;

    // Dummy HTTP client that returns fixed body. archive_hash must be the
    // real hash of the body now that ensurePackageArchiveCached verifies
    // downloads against it.
    const archive_body = "archive-cached";
    const content_hash = try hash_mod.calculateBytesHash(ctx.allocator, archive_body);
    defer ctx.allocator.free(content_hash);

    var dummy = th.DummyClient.init(ctx.allocator);
    defer dummy.deinit();
    const archive_url = try ctx.allocator.print(
        "https://repo.example.com/packages/mypkg-1.2.3-1-x86_64-{s}.pkg.tar.zst",
        .{content_hash},
    );
    defer ctx.allocator.free(archive_url);
    try dummy.set(archive_url, archive_body);
    var vtable = TransferClient.VTable{ .download_file = th.dummy_download_file };
    const client = TransferClient{ .ptr = @ptrCast(&dummy), .vtable = &vtable };

    // Prepare a dummy RepoCache for both calls
    var test_repocache = try RepoCache.init(
        ctx,
        "testrepo",
        "https://repo.example.com",
        &.{},
        100,
    );
    defer test_repocache.deinit();

    // First call: should download and cache
    var test_pkg = Package{
        .ctx = ctx,
        .name = "mypkg",
        .version = "1.2.3",
        .release = 1,
        .arch = "x86_64",
        .signature = null,
        .dependencies = undefined,
        .provisions = undefined,
        .content_hash = content_hash,
        .archive_hash = content_hash,
    };
    const cache_path = try th.ensurePackageArchiveCached(
        &test_repocache,
        &test_pkg,
        client,
    );
    defer ctx.allocator.free(cache_path);

    // File should exist and contain the expected bytes
    const cached = try std.Io.Dir.readFileAlloc(std.Io.Dir.cwd(), path.currentIo(), cache_path, ctx.allocator, .limited(1024));
    defer ctx.allocator.free(cached);
    try std.testing.expectEqualStrings("archive-cached", cached);
    // Second call: should hit cache and keep the original cached bytes.
    try dummy.set(archive_url, "should-not-be-used");
    const cache_path2 = try th.ensurePackageArchiveCached(
        &test_repocache,
        &test_pkg,
        client,
    );
    defer ctx.allocator.free(cache_path2);

    // File should still contain the original cached bytes
    const cached2 = try std.Io.Dir.readFileAlloc(std.Io.Dir.cwd(), path.currentIo(), cache_path2, ctx.allocator, .limited(1024));
    defer ctx.allocator.free(cached2);
    try std.testing.expectEqualStrings("archive-cached", cached2);
    // test_repocache cleanup handled by defer test_repocache.deinit() above
}

test "isValidUrl is stable for file:// URLs" {
    const url = "file:///tmp/testfile";
    try std.testing.expect(isValidUrl(url));
    try std.testing.expect(isValidUrl(url));
}

test "downloadFile rejects non-HTTPS URLs when required" {
    var ctx = Context.init(std.testing.allocator, null);
    defer ctx.deinit();
    const dummy_client = TransferClient{ .ptr = undefined, .vtable = undefined };
    try std.testing.expectError(
        error.InvalidInput,
        downloadFile(dummy_client, &ctx, "http://example.com/config.kdl", "/tmp/mere-https-test", .{ .https_only = true }),
    );
}

test "downloadFile enforces max_bytes while streaming" {
    const helpers = @import("test_helpers.zig");
    var test_env = try helpers.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }
    const ctx = &test_env.ctx;
    const src_path = try std.fs.path.join(ctx.allocator, &.{ test_env.path, "bounded-source" });
    defer ctx.allocator.free(src_path);
    const dst_path = try std.fs.path.join(ctx.allocator, &.{ test_env.path, "bounded-destination" });
    defer ctx.allocator.free(dst_path);
    const source_bytes = "1234567890";
    const source_file = try std.Io.Dir.createFileAbsolute(path.currentIo(), src_path, .{});
    try source_file.writeStreamingAll(path.currentIo(), source_bytes);
    source_file.close(path.currentIo());

    const url_buf = try ctx.allocator.printSentinel("file://{s}", .{src_path}, 0);
    defer ctx.allocator.free(url_buf);
    const http_client = try HttpTransferClient.init(ctx, "mere");
    defer HttpTransferClient.cleanupFn(ctx, http_client);

    try std.testing.expectError(
        error.DownloadTooLarge,
        downloadFile(http_client.client(), ctx, url_buf[0.. :0], dst_path, .{ .max_bytes = source_bytes.len - 1 }),
    );
    try std.testing.expect(!path.fileExists(dst_path));
}

/// A local HTTP/1.1 server for transfer tests, one connection at a time.
///
/// - `/data`: `test_body`, honoring `Range: bytes=N-` with 206 (or 416 at the end)
/// - `/ignores-range`: `test_body` with 200, whatever the range
/// - `/redirect`: 302 to `/data`; `/loop`: 302 to itself
/// - `/stall`: promises `test_body.len` bytes, sends 3, then goes silent
/// - anything else: 404
const TestHttpServer = struct {
    server: std.Io.net.Server,
    future: std.Io.Future(void),
    port: u16,
    requests: std.atomic.Value(usize) = .init(0),

    const test_body = "0123456789abcdefghij";

    fn start(ts: *TestHttpServer) !void {
        const io = path.currentIo();
        const address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
        ts.server = try address.listen(io, .{ .reuse_address = true });
        ts.port = ts.server.socket.address.getPort();
        ts.future = io.concurrent(serve, .{ ts, io }) catch {
            ts.server.deinit(io);
            return error.SkipZigTest;
        };
    }

    fn stop(ts: *TestHttpServer) void {
        const io = path.currentIo();
        ts.future.cancel(io);
        ts.server.deinit(io);
    }

    fn url(ts: *TestHttpServer, buf: []u8, route: []const u8) ![:0]const u8 {
        return std.mem.printSentinel(buf, "http://127.0.0.1:{d}{s}", .{ ts.port, route }, 0);
    }

    fn serve(ts: *TestHttpServer, io: std.Io) void {
        while (true) {
            const stream = ts.server.accept(io) catch |err| {
                if (err != error.Canceled) std.debug.print("test HTTP server stopped: {s}\n", .{@errorName(err)});
                return;
            };
            defer stream.close(io);
            ts.handle(io, stream) catch |err| switch (err) {
                error.Canceled => return,
                else => {},
            };
        }
    }

    fn handle(ts: *TestHttpServer, io: std.Io, stream: std.Io.net.Stream) !void {
        var read_buf: [4096]u8 = undefined;
        var write_buf: [4096]u8 = undefined;
        var reader = stream.reader(io, &read_buf);
        var writer = stream.writer(io, &write_buf);
        const w = &writer.interface;

        const request_line = try reader.interface.takeDelimiterInclusive('\n');
        var parts = std.mem.tokenizeScalar(u8, request_line, ' ');
        _ = parts.next();
        var route_buf: [256]u8 = undefined;
        const route_raw = parts.next() orelse return;
        const route = route_buf[0..route_raw.len];
        @memcpy(route, route_raw);
        var range_start: ?usize = null;
        while (true) {
            const line = std.mem.trimEnd(u8, try reader.interface.takeDelimiterInclusive('\n'), "\r\n");
            if (line.len == 0) break;
            if (std.ascii.startsWithIgnoreCase(line, "range: bytes=")) {
                const value = line["range: bytes=".len..];
                const dash = std.mem.indexOfScalar(u8, value, '-') orelse continue;
                range_start = try std.fmt.parseInt(usize, value[0..dash], 10);
            }
        }
        _ = ts.requests.fetchAdd(1, .monotonic);

        const body = test_body;
        if (std.mem.eql(u8, route, "/data")) {
            if (range_start) |offset| {
                if (offset >= body.len) {
                    try w.print("HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */{d}\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", .{body.len});
                } else {
                    try w.print("HTTP/1.1 206 Partial Content\r\nContent-Range: bytes {d}-{d}/{d}\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ offset, body.len - 1, body.len, body.len - offset, body[offset..] });
                }
            } else {
                try w.print("HTTP/1.1 200 OK\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ body.len, body });
            }
        } else if (std.mem.eql(u8, route, "/ignores-range")) {
            try w.print("HTTP/1.1 200 OK\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ body.len, body });
        } else if (std.mem.eql(u8, route, "/redirect")) {
            try w.writeAll("HTTP/1.1 302 Found\r\nLocation: /data\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
        } else if (std.mem.eql(u8, route, "/bad-redirect")) {
            try w.writeAll("HTTP/1.1 302 Found\r\nLocation: //host:port/data\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
        } else if (std.mem.eql(u8, route, "/loop")) {
            try w.writeAll("HTTP/1.1 302 Found\r\nLocation: /loop\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
        } else if (std.mem.eql(u8, route, "/stall")) {
            try w.print("HTTP/1.1 200 OK\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ body.len, body[0..3] });
            try w.flush();
            try io.sleep(.fromSeconds(30), .awake);
        } else {
            try w.writeAll("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
        }
        try w.flush();
    }
};

fn readTestFile(allocator: std.mem.Allocator, file_path: []const u8) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(path.currentIo(), file_path, allocator, .limited(1 << 20));
}

test "HTTP downloads: full, resumed, range ignored, already complete" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }
    const ctx = &test_env.ctx;
    var server: TestHttpServer = undefined;
    try server.start();
    defer server.stop();
    const http_client = try HttpTransferClient.init(ctx, "mere-test");
    defer HttpTransferClient.cleanupFn(ctx, http_client);
    const client = http_client.client();
    var url_buf: [128]u8 = undefined;
    const body = TestHttpServer.test_body;

    const cases = [_]struct { route: []const u8, partial: []const u8 }{
        .{ .route = "/data", .partial = "" },
        .{ .route = "/data", .partial = body[0..7] },
        .{ .route = "/ignores-range", .partial = "stale!" },
        .{ .route = "/data", .partial = body },
        .{ .route = "/redirect", .partial = "" },
    };
    for (cases, 0..) |case, i| {
        var name_buf: [32]u8 = undefined;
        const name = try std.mem.print(&name_buf, "http-{d}", .{i});
        const dest = try std.fs.path.join(ctx.allocator, &.{ test_env.path, name });
        defer ctx.allocator.free(dest);
        if (case.partial.len > 0) {
            const part = try ctx.allocator.print("{s}.part", .{dest});
            defer ctx.allocator.free(part);
            const f = try path.makePathAndOpenFile(part);
            defer f.close(path.currentIo());
            try f.writeStreamingAll(path.currentIo(), case.partial);
        }
        try downloadFile(client, ctx, try server.url(&url_buf, case.route), dest, .{});
        const content = try readTestFile(ctx.allocator, dest);
        defer ctx.allocator.free(content);
        try std.testing.expectEqualStrings(body, content);
    }
}

test "HTTP downloads report status, redirect loops, size limits and stalls" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }
    const ctx = &test_env.ctx;
    var server: TestHttpServer = undefined;
    try server.start();
    defer server.stop();
    const http_client = try HttpTransferClient.init(ctx, "mere-test");
    defer HttpTransferClient.cleanupFn(ctx, http_client);
    const client = http_client.client();
    var url_buf: [128]u8 = undefined;
    const dest = try std.fs.path.join(ctx.allocator, &.{ test_env.path, "out" });
    defer ctx.allocator.free(dest);

    try std.testing.expectError(error.Network, downloadFile(client, ctx, try server.url(&url_buf, "/missing"), dest, .{ .allow_resume = false }));
    try std.testing.expectEqualStrings("HTTP 404", ctx.getDiagnosticContext().details.?);

    try std.testing.expectError(error.Network, downloadFile(client, ctx, try server.url(&url_buf, "/loop"), dest, .{ .allow_resume = false }));
    try std.testing.expectEqualStrings("more than 10 redirects", ctx.getDiagnosticContext().details.?);

    try std.testing.expectError(error.DownloadTooLarge, downloadFile(client, ctx, try server.url(&url_buf, "/data"), dest, .{ .allow_resume = false, .max_bytes = 5 }));

    const start = transport.monotonicMillis(path.currentIo());
    try std.testing.expectError(error.ConnectionTimeout, downloadFile(client, ctx, try server.url(&url_buf, "/stall"), dest, .{ .allow_resume = false, .timeout = 1 }));
    const elapsed = transport.monotonicMillis(path.currentIo()) - start;
    try std.testing.expect(elapsed >= 1000 and elapsed < 5000);
    try std.testing.expect(!path.fileExists(dest));
}

test "downloadBatch fetches several URLs concurrently" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }
    const ctx = &test_env.ctx;
    var server: TestHttpServer = undefined;
    try server.start();
    defer server.stop();
    const http_client = try HttpTransferClient.init(ctx, "mere-test");
    defer HttpTransferClient.cleanupFn(ctx, http_client);

    var digest: [std.crypto.hash.Blake3.digest_length]u8 = undefined;
    std.crypto.hash.Blake3.hash(TestHttpServer.test_body, &digest, .{});
    const good_hash = std.fmt.bytesToHex(digest, .lower);
    const bad_hash: [64]u8 = @splat('0');

    var url_bufs: [5][128]u8 = undefined;
    var dests: [5][]u8 = undefined;
    var requests: [5]BatchDownloadRequest = undefined;
    for (&requests, 0..) |*req, i| {
        dests[i] = try ctx.allocator.print("{s}/batch-{d}", .{ test_env.path, i });
        req.* = .{
            .url = try server.url(&url_bufs[i], if (i % 2 == 0) "/data" else "/redirect"),
            .dest_path = dests[i],
            .options = .{ .expected_hash = &good_hash },
        };
    }
    defer for (dests) |d| ctx.allocator.free(d);

    try downloadBatch(http_client.client(), ctx, &requests);
    for (dests) |d| {
        const content = try readTestFile(ctx.allocator, d);
        defer ctx.allocator.free(content);
        try std.testing.expectEqualStrings(TestHttpServer.test_body, content);
    }

    // One mismatched hash fails the batch; the others still complete.
    for (&requests, 0..) |*req, i| {
        ctx.allocator.free(dests[i]);
        dests[i] = try ctx.allocator.print("{s}/second-{d}", .{ test_env.path, i });
        req.dest_path = dests[i];
        if (i == 3) req.options.expected_hash = &bad_hash;
    }
    try std.testing.expectError(error.SignatureVerificationFailed, downloadBatch(http_client.client(), ctx, &requests));
    for (dests, 0..) |d, i| try std.testing.expectEqual(i != 3, path.fileExists(d));
}

test "transfer refuses non-HTTPS URLs when HTTPS is required" {
    var shared: transport.Shared = .{ .http = undefined, .user_agent = "mere-test" };
    var t: transport.Transfer = .{
        .shared = &shared,
        .url = "http://127.0.0.1:1/file",
        .file = undefined,
        .initial_size = 0,
        .options = .{ .stall_seconds = 1, .https_only = true },
    };
    t.run(path.currentIo());
    try std.testing.expectEqual(transport.Failure.other, t.failure);
    try std.testing.expectEqualStrings("unsupported URL scheme 'http'", t.detail());
}

test "isValidUrl accepts http, https and file URLs only when well formed" {
    try std.testing.expect(isValidUrl("https://example.com/a.tar.gz"));
    try std.testing.expect(isValidUrl("http://127.0.0.1:8080/x"));
    try std.testing.expect(isValidUrl("file:///tmp/x"));
    try std.testing.expect(!isValidUrl(""));
    try std.testing.expect(!isValidUrl("example.com/x"));
    try std.testing.expect(!isValidUrl("https:///nohost"));
    try std.testing.expect(!isValidUrl("https://example.com/a b"));
}

test "a file failure during a download names the file and the system error" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }
    const ctx = &test_env.ctx;
    const io = path.currentIo();
    const http_client = try HttpTransferClient.init(ctx, "mere-test");
    defer HttpTransferClient.cleanupFn(ctx, http_client);
    const client = http_client.client();

    const source = try std.fs.path.join(ctx.allocator, &.{ test_env.path, "source" });
    defer ctx.allocator.free(source);
    {
        const f = try path.makePathAndOpenFile(source);
        defer f.close(io);
        try f.writeStreamingAll(io, "content");
    }
    const url = try ctx.allocator.printSentinel("file://{s}", .{source}, 0);
    defer ctx.allocator.free(url);
    const any_hash: [64]u8 = @splat('0');

    // Each of these paths is in the way of a different step.
    try test_env.tmp.dir.createDirPath(io, "taken");
    try test_env.tmp.dir.createDirPath(io, "partial.part");
    const cases = [_]struct { dest: []const u8, options: DownloadOptions, subject: []const u8, details: []const u8 }{
        .{ .dest = "absent/out", .options = .{}, .subject = "absent/out.part", .details = "failed to create the download file: FileNotFound" },
        .{ .dest = "partial", .options = .{}, .subject = "partial.part", .details = "failed to open the partial download: IsDir" },
        .{ .dest = "partial", .options = .{ .expected_hash = &any_hash }, .subject = "partial.part", .details = "failed to hash the download: IsDir" },
        .{ .dest = "taken", .options = .{ .force = true }, .subject = "taken", .details = "failed to move the download into place: IsDir" },
    };
    for (cases) |case| {
        const dest = try std.fs.path.join(ctx.allocator, &.{ test_env.path, case.dest });
        defer ctx.allocator.free(dest);
        ctx.resetDiagnostics();
        try std.testing.expectError(error.FileSystem, downloadFile(client, ctx, url, dest, case.options));
        try errors.expectExplained(ctx, error.FileSystem, .{ .subject = case.subject, .details = case.details });
    }
}

test "a failed batch explains the error it returns and says why each download failed" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }
    const ctx = &test_env.ctx;
    var server: TestHttpServer = undefined;
    try server.start();
    defer server.stop();
    const http_client = try HttpTransferClient.init(ctx, "mere-test");
    defer HttpTransferClient.cleanupFn(ctx, http_client);

    try test_env.tmp.dir.createDirPath(path.currentIo(), "taken");
    var dests: [3][]u8 = undefined;
    for (&dests, [_][]const u8{ "gone", "taken", "fine" }) |*dest, name| {
        dest.* = try ctx.allocator.print("{s}/{s}", .{ test_env.path, name });
    }
    defer for (dests) |dest| ctx.allocator.free(dest);
    var url_bufs: [2][128]u8 = undefined;
    const missing = try server.url(&url_bufs[0], "/missing");
    const data = try server.url(&url_bufs[1], "/data");
    const requests = [_]BatchDownloadRequest{
        .{ .url = missing, .dest_path = dests[0] },
        .{ .url = data, .dest_path = dests[1], .options = .{ .force = true } },
        .{ .url = data, .dest_path = dests[2] },
    };

    // Either failure may finish first; the record must be about that one.
    if (downloadBatch(http_client.client(), ctx, &requests)) |_| {
        return error.TestExpectedError;
    } else |err| {
        const subject = switch (err) {
            error.Network => "/missing",
            error.FileSystem => "taken",
            else => return err,
        };
        try errors.expectExplained(ctx, err, .{ .subject = subject, .details = "gone: HTTP 404" });
        try errors.expectExplained(ctx, err, .{ .subject = subject, .details = "taken: failed to move the download into place: IsDir" });
    }
    try std.testing.expect(path.fileExists(dests[2]));
}

test "an unusable proxy setting is reported with what is wrong with it" {
    const env = struct {
        extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
        extern "c" fn unsetenv(name: [*:0]const u8) c_int;
    };
    var ctx = Context.init(std.testing.allocator, null);
    defer ctx.deinit();
    if (std.c.getenv("http_proxy") != null) return error.SkipZigTest;
    try std.testing.expectEqual(@as(c_int, 0), env.setenv("http_proxy", "http://127.0.0.1:port", 1));
    defer _ = env.unsetenv("http_proxy");
    try std.testing.expectError(error.InvalidInput, HttpTransferClient.init(&ctx, "mere-test"));
    try errors.expectExplained(&ctx, error.InvalidInput, .{ .subject = "proxy", .details = "all_proxy: UriMissingHost" });
}

test "a file failure during the transfer is not reported as a network error" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }
    const ctx = &test_env.ctx;
    const io = path.currentIo();
    const http_client = try HttpTransferClient.init(ctx, "mere-test");
    defer HttpTransferClient.cleanupFn(ctx, http_client);
    const client = http_client.client();
    const dest = try std.fs.path.join(ctx.allocator, &.{ test_env.path, "out" });
    defer ctx.allocator.free(dest);

    // The source of a file:// URL is missing, or is a directory.
    try test_env.tmp.dir.createDirPath(io, "directory");
    for ([_][]const u8{ "missing", "directory" }, [_][]const u8{ "FileNotFound", "IsDir" }) |name, reason| {
        const url = try ctx.allocator.printSentinel("file://{s}/{s}", .{ test_env.path, name }, 0);
        defer ctx.allocator.free(url);
        const details = try ctx.allocator.print("failed to read the source file: {s}", .{reason});
        defer ctx.allocator.free(details);
        ctx.resetDiagnostics();
        try std.testing.expectError(error.FileSystem, downloadFile(client, ctx, url, dest, .{ .allow_resume = false }));
        try errors.expectExplained(ctx, error.FileSystem, .{ .subject = name, .details = details });
    }

    // The disk fills up while the download is written.
    if (!path.fileExists("/dev/full")) return error.SkipZigTest;
    try test_env.tmp.dir.symLink(io, "/dev/full", "full.part", .{});
    const full = try std.fs.path.join(ctx.allocator, &.{ test_env.path, "full" });
    defer ctx.allocator.free(full);
    var server: TestHttpServer = undefined;
    try server.start();
    defer server.stop();
    var url_buf: [128]u8 = undefined;
    ctx.resetDiagnostics();
    try std.testing.expectError(error.FileSystem, downloadFile(client, ctx, try server.url(&url_buf, "/data"), full, .{}));
    try errors.expectExplained(ctx, error.FileSystem, .{ .subject = "full.part", .details = "failed to write the download: NoSpaceLeft" });
}

test "a file that may not be used is a permission failure" {
    var ctx = Context.init(std.testing.allocator, null);
    defer ctx.deinit();
    for ([_]anyerror{ error.AccessDenied, error.PermissionDenied, error.ReadOnlyFileSystem }) |cause| {
        const err = fileFailure(&ctx, cause, "/cache/source.part", "create the download file");
        try std.testing.expectEqual(error.PermissionDenied, err);
        try errors.expectExplained(&ctx, err, .{ .subject = "/cache/source.part", .details = @errorName(cause) });
    }
}

test "a redirect to an invalid address says what is wrong with it" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }
    const ctx = &test_env.ctx;
    const allocator = ctx.allocator;
    var server: TestHttpServer = undefined;
    try server.start();
    defer server.stop();
    const http_client = try HttpTransferClient.init(ctx, "mere-test");
    defer HttpTransferClient.cleanupFn(ctx, http_client);
    var url_buf: [128]u8 = undefined;
    const dest = try std.fs.path.join(allocator, &.{ test_env.path, "out" });
    defer allocator.free(dest);

    try std.testing.expectError(error.Network, downloadFile(http_client.client(), ctx, try server.url(&url_buf, "/bad-redirect"), dest, .{ .allow_resume = false }));
    try errors.expectExplained(ctx, error.Network, .{ .details = "redirect to an invalid address (UnexpectedCharacter)" });
}
