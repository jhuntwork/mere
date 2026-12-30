//! Moving bytes from a URL into a file: HTTP and HTTPS through
//! `std.http.Client`, and `file://` as a local copy.
//!
//! A `Transfer` runs as a concurrent task and never touches the caller's
//! `Context`; it reports progress through atomics and its outcome through its
//! own fields. `supervise` runs a set of them from the calling thread, a few at
//! a time: it emits nothing itself, but polls progress for the caller and
//! cancels a transfer that stalls or runs past its deadline.

const std = @import("std");
const Io = std.Io;

pub const max_redirects = 10;

/// Settings shared by every transfer of one client. Read-only while transfers run.
pub const Shared = struct {
    http: *std.http.Client,
    user_agent: []const u8,
    /// The `no_proxy` environment value, if a proxy is configured.
    no_proxy: ?[]const u8 = null,
};

pub const Options = struct {
    /// Fail a transfer that receives no bytes for this many seconds, counted
    /// from its start (so it also bounds connecting and the TLS handshake).
    stall_seconds: u32,
    /// Fail a transfer still running after this many seconds.
    total_seconds: ?u32 = null,
    /// Fail before writing past this many bytes of file.
    max_bytes: ?u64 = null,
    /// Refuse a URL, or a redirect, that is not HTTPS.
    https_only: bool = false,
};

pub const Failure = enum {
    none,
    /// Stalled or past its deadline; canceled by `supervise`.
    timeout,
    too_large,
    /// The server answered with a status we cannot use; see `status`.
    http_status,
    /// The source of a `file://` URL could not be read; see `cause`.
    source_file,
    /// `file` could not be written; see `cause`.
    destination_file,
    /// Anything else; see `detail`.
    other,
};

pub const Transfer = struct {
    shared: *const Shared,
    url: []const u8,
    file: std.Io.File,
    /// Bytes already in `file` to resume after. Set to 0 if the server
    /// ignores the range and the file is rewritten from the start.
    initial_size: u64,
    options: Options,

    /// Bytes in the file so far: resumed bytes plus bytes received.
    bytes_now: std.atomic.Value(u64) = .init(0),
    /// Expected final size, or 0 when the server did not say.
    bytes_total: std.atomic.Value(u64) = .init(0),
    /// Monotonic milliseconds of the last bytes received, or of the start.
    last_progress_ms: std.atomic.Value(i64) = .init(0),
    done: std.atomic.Value(bool) = .init(false),

    failure: Failure = .none,
    status: u16 = 0,
    /// The system error behind `source_file` and `destination_file`.
    cause: anyerror = error.Unexpected,
    detail_buf: [256]u8 = undefined,
    detail_len: usize = 0,

    pub fn detail(t: *const Transfer) []const u8 {
        return t.detail_buf[0..t.detail_len];
    }

    fn setDetail(t: *Transfer, comptime fmt: []const u8, args: anytype) void {
        // A message too long for the buffer is kept truncated.
        t.detail_len = if (std.mem.print(&t.detail_buf, fmt, args)) |written| written.len else |_| t.detail_buf.len;
    }

    /// Record a failure on a local file, and return its error.
    fn failFile(t: *Transfer, failure: Failure, err: anyerror) anyerror {
        t.failure = failure;
        t.cause = err;
        return err;
    }

    /// The task body. Never returns an error: the outcome is in `failure`.
    pub fn run(t: *Transfer, io: Io) void {
        defer t.done.store(true, .release);
        t.bytes_now.store(t.initial_size, .monotonic);
        t.last_progress_ms.store(monotonicMillis(io), .monotonic);
        const result = if (std.mem.startsWith(u8, t.url, "file://")) t.runFile(io) else t.runHttp(io);
        result catch |err| {
            if (t.failure == .none) {
                t.failure = .other;
                t.setDetail("{s}", .{describeError(err)});
            }
        };
    }

    fn runFile(t: *Transfer, io: Io) !void {
        const uri = try std.Uri.parse(t.url);
        var path_buf: [std.fs.max_path_bytes]u8 = undefined;
        const source_path = switch (uri.path) {
            .raw => |raw| raw,
            .percent_encoded => |encoded| blk: {
                if (encoded.len > path_buf.len) return error.NameTooLong;
                break :blk std.Uri.percentDecodeBackwards(&path_buf, encoded);
            },
        };
        const source = std.Io.Dir.openFileAbsolute(io, source_path, .{ .allow_directory = false }) catch |err| return t.failFile(.source_file, err);
        defer source.close(io);
        const size = source.length(io) catch |err| return t.failFile(.source_file, err);
        if (t.initial_size > size) try t.restartFromZero(io);
        if (t.initial_size == size) {
            t.bytes_total.store(size, .monotonic);
            return;
        }
        t.bytes_total.store(size, .monotonic);
        var read_buf: [64 * 1024]u8 = undefined;
        var reader = source.reader(io, &read_buf);
        reader.seekTo(t.initial_size) catch |err| return t.failFile(.source_file, err);
        t.copyBody(io, &reader.interface) catch |err| switch (err) {
            error.ReadFailed => return t.failFile(.source_file, reader.err orelse err),
            else => return err,
        };
    }

    fn runHttp(t: *Transfer, io: Io) !void {
        // Alternating buffers: a redirect target is resolved against the
        // previous URI, which may itself live in the other buffer.
        var uri_bufs: [2][8192]u8 = undefined;
        var which: usize = 0;
        var uri = try std.Uri.parse(t.url);
        var redirects: usize = 0;
        while (true) {
            const scheme_ok = if (t.options.https_only)
                std.ascii.eqlIgnoreCase(uri.scheme, "https")
            else
                std.ascii.eqlIgnoreCase(uri.scheme, "https") or std.ascii.eqlIgnoreCase(uri.scheme, "http");
            if (!scheme_ok) {
                t.failure = .other;
                if (redirects > 0)
                    t.setDetail("refused to follow a redirect to a {s} URL", .{uri.scheme})
                else
                    t.setDetail("unsupported URL scheme '{s}'", .{uri.scheme});
                return error.UnsupportedUriScheme;
            }

            var range_buf: [48]u8 = undefined;
            const range_header: []const std.http.Header = if (t.initial_size > 0)
                &.{.{ .name = "range", .value = try std.mem.print(&range_buf, "bytes={d}-", .{t.initial_size}) }}
            else
                &.{};

            var req = try t.shared.http.request(.GET, uri, .{
                .redirect_behavior = .unhandled,
                .connection = try t.directConnection(uri),
                .headers = .{
                    .user_agent = .{ .override = t.shared.user_agent },
                    // Ask for the bytes as stored, as curl did: an archive
                    // must not arrive re-encoded.
                    .accept_encoding = .omit,
                },
                .extra_headers = range_header,
            });
            defer req.deinit();
            // Take whatever encoding the server sends anyway, as raw bytes.
            req.accept_encoding = @splat(true);
            try req.sendBodiless();
            // Redirects are followed here, not by the client, so it needs no buffer.
            var no_redirect_buf: [0]u8 = .{};
            var response = try req.receiveHead(&no_redirect_buf);
            const status = response.head.status;

            if (status.class() == .redirect) {
                const location = response.head.location orelse {
                    t.failure = .other;
                    t.setDetail("redirect without a location", .{});
                    return error.HttpRedirectLocationMissing;
                };
                redirects += 1;
                if (redirects > max_redirects) {
                    t.failure = .other;
                    t.setDetail("more than {d} redirects", .{max_redirects});
                    return error.TooManyHttpRedirects;
                }
                which ^= 1;
                const buf = &uri_bufs[which];
                if (location.len > buf.len) return error.HttpRedirectLocationOversize;
                @memcpy(buf[0..location.len], location);
                var aux: []u8 = buf[0..];
                uri = uri.resolveInPlace(location.len, &aux) catch |err| {
                    t.failure = .other;
                    t.setDetail("redirect to an invalid address ({s})", .{@errorName(err)});
                    return error.HttpRedirectLocationInvalid;
                };
                continue;
            }

            const code: u16 = @backingInt(status);
            t.status = code;
            switch (code) {
                200 => if (t.initial_size > 0) try t.restartFromZero(io),
                206 => if (t.initial_size > 0 and !contentRangeStartsAt(response.head, t.initial_size)) {
                    t.failure = .other;
                    t.setDetail("server resumed at a different offset than requested", .{});
                    return error.HttpHeadersInvalid;
                },
                // The partial file already holds the whole resource.
                416 => if (t.initial_size > 0) {
                    t.bytes_total.store(t.initial_size, .monotonic);
                    return;
                } else {
                    t.failure = .http_status;
                    return error.HttpStatus;
                },
                else => {
                    t.failure = .http_status;
                    return error.HttpStatus;
                },
            }
            if (response.head.content_length) |len| t.bytes_total.store(t.initial_size + len, .monotonic);

            var transfer_buf: [64 * 1024]u8 = undefined;
            const body = response.reader(&transfer_buf);
            t.copyBody(io, body) catch |err| switch (err) {
                error.ReadFailed => {
                    if (req.reader.body_err) |body_err| return body_err;
                    if (req.connection) |connection| if (connection.getReadError()) |read_err| return read_err;
                    return error.ReadFailed;
                },
                else => |e| return e,
            };
            return;
        }
    }

    /// A connection that bypasses the client's proxy, when `no_proxy` says
    /// this host must not use it; null to let the client choose.
    fn directConnection(t: *Transfer, uri: std.Uri) !?*std.http.Client.Connection {
        const no_proxy = t.shared.no_proxy orelse return null;
        const protocol = std.http.Client.Protocol.fromUri(uri) orelse return null;
        const proxy = switch (protocol) {
            .plain => t.shared.http.http_proxy,
            .tls => t.shared.http.https_proxy,
        };
        if (proxy == null) return null;
        var host_buf: [std.Io.net.HostName.max_len]u8 = undefined;
        const host = try std.Io.net.HostName.fromUri(uri, &host_buf);
        if (!bypassesProxy(no_proxy, host.bytes)) return null;
        const port: u16 = uri.port orelse switch (protocol) {
            .plain => 80,
            .tls => 443,
        };
        return try t.shared.http.connectTcp(host, port, protocol);
    }

    /// The server ignored the range: rewrite the file from the start.
    fn restartFromZero(t: *Transfer, io: Io) !void {
        t.file.setLength(io, 0) catch |err| return t.failFile(.destination_file, err);
        t.initial_size = 0;
        t.bytes_now.store(0, .monotonic);
    }

    fn copyBody(t: *Transfer, io: Io, body: *std.Io.Reader) !void {
        var offset = t.initial_size;
        var chunk: [64 * 1024]u8 = undefined;
        while (true) {
            const n = try body.readSliceShort(&chunk);
            if (n == 0) break;
            if (t.options.max_bytes) |limit| {
                if (offset + n > limit) {
                    t.failure = .too_large;
                    return error.DownloadTooLarge;
                }
            }
            t.file.writePositionalAll(io, chunk[0..n], offset) catch |err| return t.failFile(.destination_file, err);
            offset += n;
            t.bytes_now.store(offset, .monotonic);
            t.last_progress_ms.store(monotonicMillis(io), .monotonic);
            // `readSliceShort` fills the buffer unless the stream has ended.
            if (n < chunk.len) break;
        }
    }
};

fn contentRangeStartsAt(head: std.http.Client.Response.Head, offset: u64) bool {
    var it = head.iterateHeaders();
    while (it.next()) |header| {
        if (!std.ascii.eqlIgnoreCase(header.name, "content-range")) continue;
        // "bytes START-END/TOTAL"
        const rest = std.mem.trimStart(u8, header.value, " ");
        if (!std.ascii.startsWithIgnoreCase(rest, "bytes ")) return false;
        const range = std.mem.trimStart(u8, rest["bytes ".len..], " ");
        const dash = std.mem.indexOfScalar(u8, range, '-') orelse return false;
        const start = std.fmt.parseInt(u64, range[0..dash], 10) catch return false;
        return start == offset;
    }
    // No Content-Range on a 206 to a single range: trust the request.
    return true;
}

/// Whether `host` matches the `no_proxy` list: comma- or space-separated
/// names, each matching itself and its subdomains, or `*` for every host.
pub fn bypassesProxy(no_proxy: []const u8, host: []const u8) bool {
    var it = std.mem.tokenizeAny(u8, no_proxy, ", ");
    while (it.next()) |raw_entry| {
        if (std.mem.eql(u8, raw_entry, "*")) return true;
        var entry = std.mem.trimStart(u8, raw_entry, ".");
        if (std.mem.lastIndexOfScalar(u8, entry, ':')) |colon| {
            // Drop a port, but not part of an IPv6 address.
            if (std.mem.indexOfScalar(u8, entry, ':') == colon) entry = entry[0..colon];
        }
        if (entry.len == 0) continue;
        if (std.ascii.eqlIgnoreCase(host, entry)) return true;
        if (host.len > entry.len and
            std.ascii.endsWithIgnoreCase(host, entry) and
            host[host.len - entry.len - 1] == '.') return true;
    }
    return false;
}

/// A short description of a transfer error for the user.
pub fn describeError(err: anyerror) []const u8 {
    return switch (err) {
        error.TlsInitializationFailed => "TLS handshake failed: the server's TLS setup is not supported or its certificate could not be verified",
        error.CertificateBundleLoadFailure => "failed to load the system CA certificates",
        error.UnknownHostName, error.NameServerFailure, error.HostLacksNetworkAddresses => "could not resolve host",
        error.ConnectionRefused => "connection refused",
        error.NetworkUnreachable, error.HostUnreachable, error.NetworkDown => "network unreachable",
        error.ConnectionResetByPeer, error.ConnectionAborted, error.BrokenPipe, error.EndOfStream, error.HttpChunkTruncated, error.TlsConnectionTruncated => "connection closed before the transfer finished",
        error.TooManyHttpRedirects => "too many redirects",
        error.HttpRedirectLocationMissing, error.HttpRedirectLocationInvalid, error.HttpRedirectLocationOversize => "invalid redirect",
        error.UnsupportedUriScheme => "unsupported URL scheme",
        error.FileNotFound => "file not found",
        error.AccessDenied, error.PermissionDenied => "permission denied",
        else => @errorName(err),
    };
}

/// The `Io` vtable of `withLibcResolver`: `inner`'s, with `netLookup` replaced.
var libc_resolver_vtable: Io.VTable = undefined;
var libc_resolver_inner: ?*const Io.VTable = null;

/// `inner`, except that host names are resolved with libc's `getaddrinfo`.
///
/// std 0.17's resolver sends all its DNS queries in one `sendmmsg` call, and
/// that call stops at the first nameserver it cannot reach. With such a
/// nameserver in resolv.conf (an IPv6 one on an IPv4-only network, as
/// Tailscale configures), the remaining queries go out only on the retry,
/// 2.5 seconds later, on every new host. musl sends each query on its own.
/// Remove once std's resolver tolerates a nameserver it cannot reach.
///
/// Everything else, cancellation included, is `inner`'s: the vtable is
/// copied with one entry changed and `userdata` is kept. The first call
/// sets up the vtable; later calls must pass the same `inner`.
pub fn withLibcResolver(inner: Io) Io {
    if (libc_resolver_inner) |vtable| {
        // mere has one Io for its whole run.
        std.debug.assert(vtable == inner.vtable);
    } else {
        libc_resolver_vtable = inner.vtable.*;
        libc_resolver_vtable.netLookup = libcNetLookup;
        libc_resolver_inner = inner.vtable;
    }
    return .{ .userdata = inner.userdata, .vtable = &libc_resolver_vtable };
}

fn libcNetLookup(
    userdata: ?*anyopaque,
    host_name: std.Io.net.HostName,
    resolved: *Io.Queue(std.Io.net.HostName.LookupResult),
    options: std.Io.net.HostName.LookupOptions,
) std.Io.net.HostName.LookupError!void {
    const io: Io = .{ .userdata = userdata, .vtable = &libc_resolver_vtable };
    defer resolved.close(io);

    var name_buf: [std.Io.net.HostName.max_len + 1]u8 = undefined;
    const name = std.mem.printSentinel(&name_buf, "{s}", .{host_name.bytes}, 0) catch |err| switch (err) {
        // Longer than any host name can be.
        error.NoSpaceLeft => return error.UnknownHostName,
    };
    const hints: std.c.addrinfo = .{
        .flags = .{},
        .family = if (options.family) |family| switch (family) {
            .ip4 => std.posix.AF.INET,
            .ip6 => std.posix.AF.INET6,
        } else std.posix.AF.UNSPEC,
        .socktype = std.posix.SOCK.STREAM,
        .protocol = 0,
        .addrlen = 0,
        .addr = null,
        .canonname = null,
        .next = null,
    };
    var result: ?*std.c.addrinfo = null;
    switch (std.c.getaddrinfo(name.ptr, null, &hints, &result)) {
        @as(std.c.EAI, @fromBackingInt(@intCast(0))) => {},
        .NONAME, .NODATA => return error.UnknownHostName,
        else => return error.NameServerFailure,
    }
    defer if (result) |list| std.c.freeaddrinfo(list);

    // The caller's queue is guaranteed not to block for 16 results.
    var count: usize = 0;
    var it = result;
    while (it) |info| : (it = info.next) {
        if (count == 15) break;
        const sa = info.addr orelse continue;
        const address: std.Io.net.IpAddress = switch (info.family) {
            std.posix.AF.INET => blk: {
                const in: *const std.posix.sockaddr.in = @ptrCast(@alignCast(sa));
                break :blk .{ .ip4 = .{ .bytes = @bitCast(in.addr), .port = options.port } };
            },
            std.posix.AF.INET6 => blk: {
                const in6: *const std.posix.sockaddr.in6 = @ptrCast(@alignCast(sa));
                break :blk .{ .ip6 = .{
                    .bytes = in6.addr,
                    .port = options.port,
                    .flow = in6.flowinfo,
                    .interface = .{ .index = in6.scope_id },
                } };
            },
            else => continue,
        };
        resolved.putOne(io, .{ .address = address }) catch |err| switch (err) {
            error.Closed => unreachable, // closed only by this function
            error.Canceled => |e| return e,
        };
        count += 1;
    }
    if (count == 0) return error.NoAddressReturned;

    const canonical: std.Io.net.HostName = if (options.canonical_name_buffer) |buf| blk: {
        @memcpy(buf[0..host_name.bytes.len], host_name.bytes);
        break :blk .{ .bytes = buf[0..host_name.bytes.len] };
    } else host_name;
    resolved.putOne(io, .{ .canonical_name = canonical }) catch |err| switch (err) {
        error.Closed => unreachable,
        error.Canceled => |e| return e,
    };
}

pub fn monotonicMillis(io: Io) i64 {
    const now = std.Io.Clock.awake.now(io);
    return @intCast(@divFloor(now.nanoseconds, std.time.ns_per_ms));
}

/// Run `transfers`, at most `max_parallel` at a time, from the calling thread.
///
/// `observer` is called on this thread: `observer.progress(index, transfer)`
/// about every 50 ms for running transfers, and `observer.finished(index,
/// transfer)` once each transfer is done, with its outcome set.
pub fn supervise(io: Io, transfers: []*Transfer, max_parallel: usize, observer: anytype) Io.Cancelable!void {
    const Slot = struct {
        future: ?Io.Future(void) = null,
        started_ms: i64 = 0,
    };
    var slots_buf: [16]Slot = undefined;
    std.debug.assert(max_parallel <= slots_buf.len);
    var slots: [16]?usize = @splat(null); // slot -> transfer index
    var next: usize = 0;
    var finished: usize = 0;
    var running: usize = 0;

    errdefer for (slots, 0..) |maybe_index, s| {
        if (maybe_index != null) {
            if (slots_buf[s].future) |*future| future.cancel(io);
        }
    };

    while (finished < transfers.len) {
        // Start transfers into free slots.
        for (&slots, 0..) |*slot, s| {
            if (s >= max_parallel or next >= transfers.len) break;
            if (slot.* != null) continue;
            const t = transfers[next];
            slots_buf[s] = .{ .started_ms = monotonicMillis(io) };
            if (io.concurrent(Transfer.run, .{ t, io })) |future| {
                slots_buf[s].future = future;
                slot.* = next;
                running += 1;
            } else |_| {
                // No concurrency in this Io: run in place, without a watchdog.
                t.run(io);
                observer.finished(next, t);
                finished += 1;
            }
            next += 1;
        }
        if (running == 0) continue;

        try io.sleep(.fromMilliseconds(50), .awake);
        const now = monotonicMillis(io);
        for (&slots, 0..) |*slot, s| {
            const index = slot.* orelse continue;
            const t = transfers[index];
            const state = &slots_buf[s];
            if (t.done.load(.acquire)) {
                state.future.?.await(io);
            } else {
                const stalled = now - t.last_progress_ms.load(.monotonic) > @as(i64, t.options.stall_seconds) * 1000;
                const overdue = if (t.options.total_seconds) |limit| now - state.started_ms > @as(i64, limit) * 1000 else false;
                if (!stalled and !overdue) {
                    observer.progress(index, t);
                    continue;
                }
                state.future.?.cancel(io);
                t.failure = .timeout;
            }
            observer.finished(index, t);
            slot.* = null;
            running -= 1;
            finished += 1;
        }
    }
}

test "bypassesProxy matches hosts, subdomains and wildcards" {
    try std.testing.expect(bypassesProxy("example.com", "example.com"));
    try std.testing.expect(bypassesProxy("example.com", "pkgs.example.com"));
    try std.testing.expect(bypassesProxy(".example.com", "pkgs.example.com"));
    try std.testing.expect(bypassesProxy("localhost, example.com:8080", "EXAMPLE.com"));
    try std.testing.expect(!bypassesProxy("example.com", "badexample.com"));
    try std.testing.expect(!bypassesProxy("example.com", "example.org"));
    try std.testing.expect(bypassesProxy("*", "anything"));
    try std.testing.expect(!bypassesProxy("", "anything"));
}
