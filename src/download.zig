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
            else => return ctx.fail(error.InvalidInput, "proxy", "invalid proxy URL in http_proxy, https_proxy or all_proxy"),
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

    /// Load the system CA certificates before any network transfer.
    ///
    /// std 0.17's client loads them only when its first request is HTTPS, and
    /// crashes (null `now`) when an HTTP URL redirects to HTTPS on a client
    /// that has not loaded them yet. Loading them here, before any request,
    /// avoids that. Remove once std loads them on the redirect path too.
    fn ensureCaCertificates(self: *HttpTransferClient) !void {
        if (self.ca_loaded) return;
        const io = path.currentIo();
        const now = std.Io.Clock.real.now(io);
        self.http.ca_bundle.rescan(self.http.allocator, io, now) catch |err| switch (err) {
            error.Canceled => |e| return e,
            else => return error.CertificateBundleLoadFailure,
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

        const dest_exists = blk: {
            std.Io.Dir.accessAbsolute(path.currentIo(), dest_abs, .{}) catch |err| {
                ctx.debug("destination file does not exist: {s}", .{@errorName(err)});
                break :blk false;
            };
            break :blk true;
        };

        const temp_exists = blk: {
            std.Io.Dir.accessAbsolute(path.currentIo(), temp_path, .{}) catch |err| {
                ctx.debug("temp file does not exist: {s}", .{@errorName(err)});
                break :blk false;
            };
            break :blk true;
        };

        var expected_bytes: [std.crypto.hash.Blake3.digest_length]u8 = undefined;
        if (options.expected_hash) |expected| {
            _ = std.fmt.hexToBytes(&expected_bytes, expected) catch {
                return ctx.failFmt(
                    error.InvalidInput,
                    url,
                    "invalid expected hash: must be 64 lowercase hex chars (blake3), got length={d}",
                    .{expected.len},
                );
            };
        }

        if (temp_exists and options.expected_hash != null) {
            const actual_hex_alloc = hash_mod.calculateFileHash(ctx, temp_path) catch |err| {
                return ctx.fail(err, temp_path, "failed to hash partial download file");
            };
            defer ctx.allocator.free(actual_hex_alloc);

            var hash_result: [std.crypto.hash.Blake3.digest_length]u8 = undefined;
            _ = std.fmt.hexToBytes(&hash_result, actual_hex_alloc) catch {
                return ctx.fail(error.SignatureVerificationFailed, temp_path, "failed to parse partial downloaded hash");
            };

            if (std.mem.eql(u8, &hash_result, &expected_bytes)) {
                const final_bytes_total = blk: {
                    const temp_file = std.Io.Dir.openFileAbsolute(path.currentIo(), temp_path, .{}) catch {
                        break :blk 0;
                    };
                    defer temp_file.close(path.currentIo());
                    break :blk (temp_file.stat(path.currentIo()) catch break :blk 0).size;
                };

                if (options.max_bytes) |max_bytes| {
                    if (final_bytes_total > max_bytes) {
                        return ctx.failFmt(error.DownloadTooLarge, url, "partial download exceeds the {d}-byte limit", .{max_bytes});
                    }
                }

                ctx.debug("partial download already matches expected hash; skipping network transfer", .{});
                try finalizeTempIntoDestination(ctx, temp_path, dest_abs, dest_exists, options.force);
                return final_bytes_total;
            }
        }

        var can_resume = false;
        var initial_size: u64 = 0;

        if (options.allow_resume and temp_exists) {
            ctx.debug("checking if download can be resumed", .{});
            const temp_file = std.Io.Dir.openFileAbsolute(path.currentIo(), temp_path, .{ .mode = .read_write }) catch {
                return ctx.fail(error.FileSystem, temp_path, "failed to open partial download file");
            };
            const temp_stat = temp_file.stat(path.currentIo()) catch {
                temp_file.close(path.currentIo());
                return ctx.fail(error.FileSystem, temp_path, "failed to get partial download size");
            };
            initial_size = temp_stat.size;
            temp_file.close(path.currentIo());
            can_resume = initial_size > 0;
            if (options.max_bytes) |max_bytes| {
                if (initial_size > max_bytes) {
                    return ctx.failFmt(error.DownloadTooLarge, url, "partial download exceeds the {d}-byte limit", .{max_bytes});
                }
            }

            if (can_resume) {
                emit.logFmtSeverity(ctx, null, .info, "resuming download from byte position {d}", .{initial_size});
            }
        }

        const file = if (can_resume)
            std.Io.Dir.openFileAbsolute(path.currentIo(), temp_path, .{ .mode = .read_write }) catch {
                return ctx.fail(error.FileSystem, temp_path, "failed to open download file");
            }
        else
            std.Io.Dir.createFileAbsolute(path.currentIo(), temp_path, .{
                .read = true,
                .truncate = true,
            }) catch {
                return ctx.fail(error.FileSystem, temp_path, "failed to create download file");
            };
        defer file.close(path.currentIo());

        if (can_resume) {
            var file_writer = std.Io.File.Writer.initStreaming(file, path.currentIo(), &.{});
            file_writer.seekTo(initial_size) catch {
                return ctx.fail(error.FileSystem, temp_path, "failed to seek partial download file");
            };
        }

        try self.runTransfer(ctx, file, url, options, initial_size, download_id, subject);
        const final_stat = file.stat(path.currentIo()) catch {
            return ctx.fail(error.FileSystem, temp_path, "failed to determine downloaded size");
        };
        const final_bytes_total = final_stat.size;

        if (options.max_bytes) |max_bytes| {
            if (final_bytes_total > max_bytes) {
                return ctx.failFmt(error.DownloadTooLarge, url, "download exceeds the {d}-byte limit", .{max_bytes});
            }
        }

        if (options.expected_hash != null) {
            const actual_hex_alloc = hash_mod.calculateFileHash(ctx, temp_path) catch |err| {
                return ctx.fail(err, temp_path, "failed to hash downloaded file");
            };
            defer ctx.allocator.free(actual_hex_alloc);

            var hash_result: [std.crypto.hash.Blake3.digest_length]u8 = undefined;
            _ = std.fmt.hexToBytes(&hash_result, actual_hex_alloc) catch {
                return ctx.fail(error.SignatureVerificationFailed, temp_path, "failed to parse downloaded hash");
            };
            if (!std.mem.eql(u8, &hash_result, &expected_bytes)) {
                const actual_hex = std.fmt.bytesToHex(hash_result, .lower);
                const expected_hex = options.expected_hash.?;

                ctx.setDiagnosticContextFmt(
                    url,
                    "blake3 mismatch; expected={s} actual={s}",
                    .{ expected_hex, actual_hex },
                );

                return error.SignatureVerificationFailed;
            }
        }

        ctx.debug("finalizing download", .{});
        try finalizeTempIntoDestination(ctx, temp_path, dest_abs, dest_exists, options.force);
        ctx.debug("download completed successfully", .{});
        return final_bytes_total;
    }

    fn runTransfer(
        self: *HttpTransferClient,
        ctx: *Context,
        file: std.Io.File,
        url: [:0]const u8,
        options: DownloadOptions,
        initial_size: u64,
        download_id: u64,
        subject: ui.Subject,
    ) !void {
        if (!std.mem.startsWith(u8, url, "file://")) {
            self.ensureCaCertificates() catch |err| return ctx.fail(error.Network, url, transport.describeError(err));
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
        if (transferFailure(ctx, url, &t, options.max_bytes)) |err| return err;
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

/// Record the diagnostics for a finished transfer and return its error, or
/// null if it succeeded.
fn transferFailure(ctx: *Context, subject: []const u8, t: *const transport.Transfer, max_bytes: ?u64) ?DownloadError {
    switch (t.failure) {
        .none => return null,
        .timeout => {
            ctx.setDiagnosticContext(subject, "connection timeout or stalled transfer");
            return error.ConnectionTimeout;
        },
        .too_large => {
            ctx.setDiagnosticContextFmt(subject, "download exceeds the {d}-byte limit", .{max_bytes orelse 0});
            return error.DownloadTooLarge;
        },
        .http_status => {
            ctx.setDiagnosticContextFmt(subject, "HTTP {d}", .{t.status});
            return error.Network;
        },
        .other => {
            ctx.setDiagnosticContext(subject, t.detail());
            return error.Network;
        },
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
    expected_hash: ?[]const u8,
    expected_bytes: [std.crypto.hash.Blake3.digest_length]u8 = undefined,
    force: bool,
    file_open: bool = true,
    xfer: transport.Transfer,
};

fn finalizeTempIntoDestination(ctx: *Context, temp_path: []const u8, dest_abs: []const u8, dest_exists: bool, force: bool) !void {
    if (!dest_exists) {
        std.Io.Dir.renameAbsolute(temp_path, dest_abs, path.currentIo()) catch {
            return ctx.fail(error.FileSystem, dest_abs, "failed to move download into destination");
        };
    } else if (force) {
        std.Io.Dir.deleteFileAbsolute(path.currentIo(), dest_abs) catch {
            return ctx.fail(error.FileSystem, dest_abs, "failed to remove existing destination file");
        };
        std.Io.Dir.renameAbsolute(temp_path, dest_abs, path.currentIo()) catch {
            return ctx.fail(error.FileSystem, dest_abs, "failed to replace destination file");
        };
    }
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

        const dest_exists = blk: {
            std.Io.Dir.accessAbsolute(path.currentIo(), dest_abs, .{}) catch break :blk false;
            break :blk true;
        };
        const temp_exists = blk: {
            std.Io.Dir.accessAbsolute(path.currentIo(), temp_path, .{}) catch break :blk false;
            break :blk true;
        };

        var expected_bytes: [std.crypto.hash.Blake3.digest_length]u8 = undefined;
        if (req.options.expected_hash) |expected| {
            _ = std.fmt.hexToBytes(&expected_bytes, expected) catch {
                return ctx.failFmt(
                    error.InvalidInput,
                    req.url,
                    "invalid expected hash: must be 64 lowercase hex chars (blake3), got length={d}",
                    .{expected.len},
                );
            };
        }

        if (temp_exists and req.options.expected_hash != null) {
            const actual_hex_alloc = hash_mod.calculateFileHash(ctx, temp_path) catch |err| {
                return ctx.fail(err, temp_path, "failed to hash partial download file");
            };
            defer ctx.allocator.free(actual_hex_alloc);

            var hash_result: [std.crypto.hash.Blake3.digest_length]u8 = undefined;
            _ = std.fmt.hexToBytes(&hash_result, actual_hex_alloc) catch {
                return ctx.fail(error.SignatureVerificationFailed, temp_path, "failed to parse partial downloaded hash");
            };

            if (std.mem.eql(u8, &hash_result, &expected_bytes)) {
                const final_bytes_total = blk: {
                    const temp_file = std.Io.Dir.openFileAbsolute(path.currentIo(), temp_path, .{}) catch break :blk 0;
                    defer temp_file.close(path.currentIo());
                    break :blk (temp_file.stat(path.currentIo()) catch break :blk 0).size;
                };
                try finalizeTempIntoDestination(ctx, temp_path, dest_abs, dest_exists, req.options.force);
                emit.downloadComplete(ctx, download_id, subject, final_bytes_total);
                ctx.allocator.free(temp_path);
                ctx.allocator.free(dest_abs);
                continue;
            }
        }

        var can_resume = false;
        var initial_size: u64 = 0;
        if (req.options.allow_resume and temp_exists) {
            const temp_file = std.Io.Dir.openFileAbsolute(path.currentIo(), temp_path, .{ .mode = .read_write }) catch {
                return ctx.fail(error.FileSystem, temp_path, "failed to open partial download file");
            };
            const temp_stat = temp_file.stat(path.currentIo()) catch {
                temp_file.close(path.currentIo());
                return ctx.fail(error.FileSystem, temp_path, "failed to get partial download size");
            };
            initial_size = temp_stat.size;
            temp_file.close(path.currentIo());
            can_resume = initial_size > 0;
        }

        const file = if (can_resume)
            std.Io.Dir.openFileAbsolute(path.currentIo(), temp_path, .{ .mode = .read_write }) catch {
                return ctx.fail(error.FileSystem, temp_path, "failed to open download file");
            }
        else
            std.Io.Dir.createFileAbsolute(path.currentIo(), temp_path, .{ .read = true, .truncate = true }) catch {
                return ctx.fail(error.FileSystem, temp_path, "failed to create download file");
            };
        errdefer file.close(path.currentIo());
        if (can_resume) {
            var file_writer = std.Io.File.Writer.initStreaming(file, path.currentIo(), &.{});
            file_writer.seekTo(initial_size) catch {
                return ctx.fail(error.FileSystem, temp_path, "failed to seek partial download file");
            };
        }

        sessions[session_count] = .{
            .download_id = download_id,
            .subject = subject,
            .file = file,
            .temp_path = temp_path,
            .dest_abs = dest_abs,
            .dest_exists = dest_exists,
            .expected_hash = req.options.expected_hash,
            .force = req.options.force,
            .xfer = .{
                .shared = &http_client.shared,
                .url = req.url,
                .file = file,
                .initial_size = initial_size,
                .options = HttpTransferClient.transferOptions(req.options),
            },
        };
        if (req.options.expected_hash != null) {
            sessions[session_count].expected_bytes = expected_bytes;
        }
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
        http_client.ensureCaCertificates() catch |err| return ctx.fail(error.Network, "download batch", transport.describeError(err));
    }

    var observer: BatchObserver = .{ .ctx = ctx, .sessions = sessions[0..session_count] };
    defer observer.deinit();
    transport.supervise(path.currentIo(), transfers, max_parallel_downloads, &observer) catch |err| {
        return ctx.fail(err, "download batch", "downloads canceled");
    };

    if (observer.failed_details.items.len > 0) {
        var diag: std.ArrayList(u8) = .empty;
        defer diag.deinit(ctx.allocator);
        for (observer.failed_details.items, 0..) |line, i| {
            if (i > 0) try diag.appendSlice(ctx.allocator, "; ");
            try diag.appendSlice(ctx.allocator, line);
        }
        const current_diag = ctx.getDiagnosticContext();
        const subject = current_diag.subject orelse "download batch";
        ctx.setDiagnosticContext(subject, diag.items);
    }

    if (observer.failed_labels.items.len > 0) {
        var summary: std.ArrayList(u8) = .empty;
        defer summary.deinit(ctx.allocator);
        var out_buf: std.Io.Writer.Allocating = .fromArrayList(ctx.allocator, &summary);
        const out = &out_buf.writer;

        const shown = @min(observer.failed_labels.items.len, 5);
        out.print("download failures ({d}): ", .{observer.failed_labels.items.len}) catch return error.OutOfMemory;
        var i: usize = 0;
        while (i < shown) : (i += 1) {
            if (i > 0) out.writeAll(", ") catch return error.OutOfMemory;
            out.writeAll(observer.failed_labels.items[i]) catch return error.OutOfMemory;
        }
        if (observer.failed_labels.items.len > shown) {
            out.print(", +{d} more", .{observer.failed_labels.items.len - shown}) catch return error.OutOfMemory;
        }
        summary = out_buf.toArrayList();
        ctx.debug("{s}", .{summary.items});
    }

    if (observer.first_error) |err| return err;
}

/// Progress events and per-download completion for `downloadBatch`. Called
/// by `transport.supervise` on the calling thread.
const BatchObserver = struct {
    ctx: *Context,
    sessions: []MultiDownloadSession,
    first_error: ?anyerror = null,
    failed_labels: std.ArrayList([]u8) = .empty,
    failed_details: std.ArrayList([]u8) = .empty,
    last_emitted: [max_parallel_downloads]struct { index: usize, bytes: u64 } = @splat(.{ .index = std.math.maxInt(usize), .bytes = 0 }),

    fn deinit(o: *BatchObserver) void {
        for (o.failed_labels.items) |label| o.ctx.allocator.free(label);
        o.failed_labels.deinit(o.ctx.allocator);
        for (o.failed_details.items) |detail| o.ctx.allocator.free(detail);
        o.failed_details.deinit(o.ctx.allocator);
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
        const ctx = o.ctx;
        const session = &o.sessions[index];
        const session_url = session.subject.url orelse "download";
        var session_failed = false;
        var fail_reason: []const u8 = "transfer error";
        var mismatch_expected: ?[]const u8 = null;
        var mismatch_actual: [std.crypto.hash.Blake3.digest_length * 2]u8 = undefined;
        var mismatch_actual_set = false;

        if (session.file_open) {
            session.file.close(path.currentIo());
            session.file_open = false;
        }

        if (t.failure != .none) {
            fail_reason = switch (t.failure) {
                .timeout => "timeout",
                .too_large => "too large",
                .http_status => "http error",
                .none, .other => "network error",
            };
            if (o.first_error == null) {
                o.first_error = transferFailure(ctx, session_url, t, t.options.max_bytes);
            }
            session_failed = true;
        }

        var final_bytes_total: u64 = 0;
        if (!session_failed) {
            final_bytes_total = blk: {
                const temp_file = std.Io.Dir.openFileAbsolute(path.currentIo(), session.temp_path, .{}) catch break :blk 0;
                defer temp_file.close(path.currentIo());
                break :blk (temp_file.stat(path.currentIo()) catch break :blk 0).size;
            };

            if (session.expected_hash != null) {
                var actual_hex_alloc_opt: ?[]const u8 = null;
                actual_hex_alloc_opt = hash_mod.calculateFileHash(ctx, session.temp_path) catch blk: {
                    if (o.first_error == null) {
                        ctx.setDiagnosticContext(session.temp_path, "failed to hash downloaded file");
                        o.first_error = error.FileSystem;
                    }
                    session_failed = true;
                    break :blk null;
                };
                if (actual_hex_alloc_opt) |actual_hex_alloc| {
                    defer ctx.allocator.free(actual_hex_alloc);

                    var hash_result: [std.crypto.hash.Blake3.digest_length]u8 = undefined;
                    if (std.fmt.hexToBytes(&hash_result, actual_hex_alloc)) |_| {
                        if (!std.mem.eql(u8, &hash_result, &session.expected_bytes)) {
                            const actual_hex = std.fmt.bytesToHex(hash_result, .lower);
                            const expected_hex = session.expected_hash.?;
                            if (o.first_error == null) {
                                ctx.setDiagnosticContextFmt(
                                    session_url,
                                    "blake3 mismatch; expected={s} actual={s}",
                                    .{ expected_hex, actual_hex },
                                );
                                o.first_error = error.SignatureVerificationFailed;
                            }
                            fail_reason = "hash mismatch";
                            mismatch_expected = expected_hex;
                            mismatch_actual = actual_hex;
                            mismatch_actual_set = true;
                            session_failed = true;
                        }
                    } else |_| {
                        if (o.first_error == null) {
                            ctx.setDiagnosticContext(session.temp_path, "failed to parse downloaded hash");
                            o.first_error = error.SignatureVerificationFailed;
                        }
                        fail_reason = "hash parse error";
                        session_failed = true;
                    }
                }
            }
        }

        if (!session_failed) {
            finalizeTempIntoDestination(ctx, session.temp_path, session.dest_abs, session.dest_exists, session.force) catch {
                if (o.first_error == null) {
                    ctx.setDiagnosticContext(session.dest_abs, "failed to move download into destination");
                    o.first_error = error.FileSystem;
                }
                fail_reason = "finalize error";
                session_failed = true;
            };
        }

        if (session_failed) {
            const base = std.fs.path.basename(session.dest_abs);
            const owned = ctx.allocator.print("{s} ({s})", .{ base, fail_reason }) catch null;
            if (owned) |label| {
                o.failed_labels.append(ctx.allocator, label) catch {
                    ctx.allocator.free(label);
                };
            }
            const detail = if (std.mem.eql(u8, fail_reason, "hash mismatch") and mismatch_expected != null and mismatch_actual_set)
                ctx.allocator.print("{s}: blake3 mismatch; expected={s} actual={s}", .{ base, mismatch_expected.?, &mismatch_actual }) catch null
            else
                ctx.allocator.print("{s}: {s}", .{ base, fail_reason }) catch null;
            if (detail) |line| {
                o.failed_details.append(ctx.allocator, line) catch {
                    ctx.allocator.free(line);
                };
            }
            emit.downloadError(ctx, session.download_id, session.subject);
        } else {
            emit.downloadComplete(ctx, session.download_id, session.subject, final_bytes_total);
        }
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
            const stream = ts.server.accept(io) catch return;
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
                range_start = std.fmt.parseInt(usize, value[0..dash], 10) catch null;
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
