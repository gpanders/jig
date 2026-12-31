//! Minimal HTTP/1.1 client over plain TCP and `tls.Stream`. It reuses
//! `std.http.Reader`, `std.http.Client.Response.Head`, `Method`, `Status`, and
//! `Header`.
//!
//! Workaround for Zig 0.17 stdlib gaps. `std.http.Client` embeds
//! `std.crypto.tls.Client` and cannot use another TLS backend. Return callers
//! to `std.http.Client` once Zig's stdlib adds:
//! 1. P-521 support in `std.crypto.tls.Client` (see `tls.zig`), or a pluggable
//!    TLS transport or certificate verifier on `std.http.Client`.
//! 2. The underlying TLS error from `std.http.Client.connect` in place of
//!    `error.TlsInitializationFailed`.

const std = @import("std");
const builtin = @import("builtin");

const Locked = @import("../base/locked.zig").Locked;
const logging = @import("../base/log.zig");
const trace = @import("../base/trace.zig");
const workaround = @import("../base/workaround.zig");
const helpers = @import("../testing.zig");
const proxy = @import("proxy.zig");
const tls = @import("tls.zig");

comptime {
    workaround.recheckAfter(
        "0.17.1",
        "std.http.Client cannot use another TLS backend and reports TLS errors as error.TlsInitializationFailed",
    );
}

const log = logging.Scoped(.http);

const Allocator = std.mem.Allocator;
const Io = std.Io;
const Reader = Io.Reader;
const Writer = Io.Writer;
const HostName = Io.net.HostName;
const Uri = std.Uri;
const assert = std.debug.assert;

pub const Method = std.http.Method;
pub const Status = std.http.Status;

/// Reports whether a request that failed with the HTTP status `code` can
/// succeed when it is sent again.
pub fn isRetryable(code: i64) bool {
    return switch (code) {
        408, 429, 500, 502, 503, 504, 520...524, 529 => true,
        else => false,
    };
}
pub const Header = std.http.Header;
pub const Proxies = proxy.Proxies;
pub const ResponseHead = std.http.Client.Response.Head;

const read_buffer_len: usize = 16 * 1024;
const write_buffer_len: usize = 4 * 1024;
const informational_responses_max: u8 = 8;
const max_idle_connections: u32 = 32;
const keepalive_idle_s: c_int = 15;
const keepalive_interval_s: c_int = 5;
const keepalive_count: c_int = 3;
const retransmit_timeout_s: c_int = 30;

const StreamError = Io.net.Stream.Reader.Error || Io.net.Stream.Writer.Error;

pub const Protocol = enum {
    plain,
    tls,

    pub fn fromUri(uri: Uri) ?Protocol {
        if (std.ascii.eqlIgnoreCase(uri.scheme, "http")) return .plain;
        if (std.ascii.eqlIgnoreCase(uri.scheme, "https")) return .tls;
        return null;
    }

    pub fn defaultPort(self: Protocol) u16 {
        return switch (self) {
            .plain => 80,
            .tls => 443,
        };
    }
};

/// The most addresses a host name resolves to.
pub const max_resolved = 16;

/// Resolves `host_name` to at most `max_resolved` addresses with `port`.
pub const Resolve = fn (
    io: Io,
    host_name: HostName,
    port: u16,
    out: *[max_resolved]Io.net.IpAddress,
) HostName.LookupError![]Io.net.IpAddress;

/// Resolves `host_name` through `io`. A simulated `Io` resolves the names
/// of its hosts.
pub fn resolveWithIo(
    io: Io,
    host_name: HostName,
    port: u16,
    out: *[max_resolved]Io.net.IpAddress,
) HostName.LookupError![]Io.net.IpAddress {
    var buffer: [32]HostName.LookupResult = undefined;
    var queue: Io.Queue(HostName.LookupResult) = .init(&buffer);
    var lookup = io.async(HostName.lookup, .{ host_name, io, &queue, .{ .port = port } });
    defer lookup.cancel(io) catch {};
    var len: usize = 0;
    while (queue.getOne(io)) |result| switch (result) {
        .address => |address| if (len < out.len) {
            out[len] = address;
            len += 1;
        },
        .canonical_name => {},
    } else |err| switch (err) {
        error.Canceled => return error.Canceled,
        error.Closed => {},
    }
    try lookup.await(io);
    if (len == 0) return error.NoAddressReturned;
    return out[0..len];
}

pub const Client = struct {
    allocator: Allocator,
    io: Io,
    /// Root certificates shared with other clients. Null uses `own_roots`.
    roots: ?*tls.Roots = null,
    own_roots: tls.Roots = .{},
    /// Optional caller-owned trust store. Overrides the root certificates when set.
    custom_trust: ?*const tls.TrustStore = null,
    /// The memory it refers to must outlive the client.
    proxies: Proxies = .{},
    /// Idle connections older than this are closed instead of reused.
    max_idle_age: Io.Duration = .fromSeconds(300),
    /// How long after `Response.endEarly` a request waits for the rest of that
    /// response before it opens a new connection.
    max_tail_wait: Io.Duration = .fromMilliseconds(50),
    /// Sets the options of each new TCP socket. Null keeps the system defaults.
    tune_socket: ?*const fn (Io.net.Socket.Handle) void = configureTcpSocket,
    /// Resolves a host name to the addresses to connect to, in order. The
    /// default runs the system resolver. A canceled request returns at once,
    /// even while the system resolver waits on a name server.
    resolve: *const Resolve = resolveHost,

    pool: Locked(Pool) = .init(.{}),

    const Pool = struct {
        used_count: u32 = 0,
        free: std.DoublyLinkedList = .{},
        free_len: u32 = 0,

        fn evictExpired(self: *Pool, io: Io, max_idle_age: Io.Duration, now: Io.Timestamp) void {
            while (self.free.first) |node| {
                const conn: *Connection = @alignCast(@fieldParentPtr("pool_node", node));
                if (conn.idle_since.durationTo(now).nanoseconds < max_idle_age.nanoseconds) break;
                self.free.remove(&conn.pool_node);
                self.free_len -= 1;
                log.debug("pool_evict host={s} port={d} reason=expired", .{ conn.host().bytes, conn.port });
                conn.destroy(io);
            }
        }
    };

    pub const ConnectError = HostName.ConnectError || proxy.Proxy.TunnelError || error{UnsupportedProxy};

    pub const RequestError = Allocator.Error || Io.Cancelable || tls.Error || ConnectError ||
        Reader.Error || Writer.Error || StreamError || error{
        UnsupportedUriScheme,
        UriMissingHost,
        InvalidHostName,
        InvalidUri,
        InvalidHeader,
    };

    pub const RequestOptions = struct {
        content_type: ?[]const u8 = null,
        extra_headers: []const Header = &.{},
    };

    pub fn deinit(self: *Client) void {
        assert(self.pool.inner.used_count == 0);
        while (self.pool.inner.free.popFirst()) |node| {
            const conn: *Connection = @alignCast(@fieldParentPtr("pool_node", node));
            conn.destroy(self.io);
        }
        self.own_roots.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn request(
        self: *Client,
        method: Method,
        uri: Uri,
        options: RequestOptions,
    ) RequestError!Request {
        if (!isValidUriComponent(uri.path) or (uri.query != null and !isValidUriComponent(uri.query.?))) {
            return error.InvalidUri;
        }
        for (options.extra_headers) |header| {
            if (!isToken(header.name)) return error.InvalidHeader;
            if (isManagedHeader(header.name)) return error.InvalidHeader;
            if (!isValue(header.value)) return error.InvalidHeader;
        }
        if (options.content_type) |value| {
            if (!isValue(value)) return error.InvalidHeader;
        }

        const protocol = Protocol.fromUri(uri) orelse return error.UnsupportedUriScheme;
        var host_buf: [HostName.max_len]u8 = undefined;
        const host_name = hostOf(uri, &host_buf) catch |err| switch (err) {
            error.UriMissingHost => return error.UriMissingHost,
            error.NameTooLong, error.InvalidHostName => return error.InvalidHostName,
        };
        const port = uri.port orelse protocol.defaultPort();
        const conn = try self.acquireConnection(host_name, port, protocol);
        assert(conn.tail == null);

        return .{
            .client = self,
            .connection = conn,
            .reused = conn.reused,
            .method = method,
            .uri = uri,
            .content_type = options.content_type,
            .extra_headers = options.extra_headers,
            .reader = .{
                .in = conn.reader(),
                .interface = undefined,
                .state = .ready,
                .max_head_len = read_buffer_len,
                .side = .response,
            },
        };
    }

    pub fn ensureTrustStore(self: *Client) (Allocator.Error || Io.Cancelable || tls.Error)!*const tls.TrustStore {
        if (self.custom_trust) |trust| return trust;
        return (self.roots orelse &self.own_roots).get(self.allocator, self.io);
    }

    /// Opens a TCP connection to `host_name` and `port`, through a tunnel if a
    /// proxy applies. For `.tls`, the caller does the TLS handshake.
    pub fn openStream(
        self: *const Client,
        protocol: Protocol,
        host_name: HostName,
        port: u16,
    ) ConnectError!Io.net.Stream {
        const tunnel = try self.proxies.select(protocol, host_name, port);
        const peer = if (tunnel) |found| found.host else host_name;
        const peer_port = if (tunnel) |found| found.port else port;
        const stream = try connectHost(self.io, self.resolve, peer, peer_port);
        errdefer stream.close(self.io);
        if (self.tune_socket) |tune| tune(stream.socket.handle);
        if (tunnel) |found| {
            const span = trace.begin("http.proxy");
            defer span.end();
            try found.openTunnel(self.io, stream, host_name, port);
        }
        return stream;
    }

    fn acquireConnection(
        self: *Client,
        host_name: HostName,
        port: u16,
        protocol: Protocol,
    ) RequestError!*Connection {
        const span = trace.begin("http.acquire");
        defer span.end();
        if (try self.findPooled(host_name, port, protocol)) |conn| return conn;

        const trust: ?*const tls.TrustStore = if (protocol == .tls) try self.ensureTrustStore() else null;
        log.debug("connect host={s} port={d} tls={}", .{ host_name.bytes, port, protocol == .tls });
        const stream = try self.openStream(protocol, host_name, port);
        errdefer stream.close(self.io);

        const conn: *Connection = switch (protocol) {
            .plain => try PlainConn.create(self, host_name, port, stream),
            .tls => try TlsConn.create(self, trust.?, host_name, port, stream),
        };
        {
            const guard = self.pool.lock(self.io);
            defer guard.unlock(self.io);
            guard.value.used_count += 1;
        }
        return conn;
    }

    fn findPooled(self: *Client, host_name: HostName, port: u16, protocol: Protocol) Io.Cancelable!?*Connection {
        while (try self.takePooled(host_name, port, protocol)) |conn| {
            errdefer self.discardConnection(conn);
            const probe = try probeConnection(conn);
            if (probe == .alive) {
                conn.reused = true;
                return conn;
            }
            log.debug("pool_evict host={s} port={d} reason={t}", .{ conn.host().bytes, conn.port, probe });
            self.discardConnection(conn);
        }
        return null;
    }

    fn takePooled(self: *Client, host_name: HostName, port: u16, protocol: Protocol) Io.Cancelable!?*Connection {
        const guard = try self.pool.lockCancelable(self.io);
        defer guard.unlock(self.io);
        const pool = guard.value;

        pool.evictExpired(self.io, self.max_idle_age, Io.Clock.awake.now(self.io));

        var next = pool.free.last;
        while (next) |node| {
            next = node.prev;
            const conn: *Connection = @alignCast(@fieldParentPtr("pool_node", node));
            if (conn.protocol != protocol) continue;
            if (conn.port != port) continue;
            if (!conn.host().eql(host_name)) continue;

            pool.free.remove(&conn.pool_node);
            pool.free_len -= 1;
            pool.used_count += 1;
            return conn;
        }
        return null;
    }

    fn discardConnection(self: *Client, conn: *Connection) void {
        conn.closing = true;
        self.releaseConnection(conn);
    }

    fn releaseConnection(self: *Client, conn: *Connection) void {
        const guard = self.pool.lock(self.io);
        defer guard.unlock(self.io);
        const pool = guard.value;

        pool.used_count -= 1;
        if (conn.closing) {
            conn.destroy(self.io);
            return;
        }
        if (pool.free_len >= max_idle_connections) {
            const oldest: *Connection = @alignCast(@fieldParentPtr("pool_node", pool.free.popFirst().?));
            pool.free_len -= 1;
            oldest.destroy(self.io);
        }
        conn.idle_since = Io.Clock.awake.now(self.io);
        pool.free.append(&conn.pool_node);
        pool.free_len += 1;
    }
};

fn setSockOptInt(fd: std.c.fd_t, level: i32, optname: u32, value: c_int) void {
    _ = std.c.setsockopt(fd, level, optname, &value, @sizeOf(c_int));
}

fn setTcpOptInt(fd: std.c.fd_t, optname: u32, value: c_int) void {
    setSockOptInt(fd, std.c.IPPROTO.TCP, optname, value);
}

/// The host in `uri`. An IPv6 address has no brackets.
pub fn hostOf(uri: Uri, buffer: *[HostName.max_len]u8) HostName.FromUriError!HostName {
    const host = uri.host orelse return error.UriMissingHost;
    const text = host.toRaw(buffer) catch return error.NameTooLong;
    if (text.len > 2 and text[0] == '[' and text[text.len - 1] == ']') {
        const literal = text[1 .. text.len - 1];
        if (Io.net.IpAddress.parseIp6(literal, 0)) |_| return .{ .bytes = literal } else |_| {}
    }
    return .fromUri(uri, buffer);
}

pub fn connectHost(
    io: Io,
    resolve: *const Resolve,
    host_name: HostName,
    port: u16,
) HostName.ConnectError!Io.net.Stream {
    var addrs: [max_resolved]Io.net.IpAddress = undefined;
    const resolved = if (Io.net.IpAddress.parse(host_name.bytes, port)) |ip| blk: {
        addrs[0] = ip;
        break :blk addrs[0..1];
    } else |_| blk: {
        const span = trace.begin("http.dns");
        defer span.end();
        break :blk try resolve(io, host_name, port, &addrs);
    };

    const span = trace.begin("http.tcp");
    defer span.end();
    var last_err: Io.net.IpAddress.ConnectError = error.NetworkUnreachable;
    for (resolved) |*addr| {
        return addr.connect(io, .{ .mode = .stream }) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => {
                last_err = err;
                continue;
            },
        };
    }
    return last_err;
}

/// Runs `getaddrinfo` on a detached thread and wakes the caller via a pipe so
/// `io` cancellation returns at once without waiting for an OS DNS timeout.
const LookupJob = struct {
    refs: std.atomic.Value(u32) = .init(2),
    done: std.atomic.Value(bool) = .init(false),
    write_fd: std.posix.fd_t,
    host_z: [HostName.max_len + 1]u8,
    port: u16,
    addrs: [max_resolved]Io.net.IpAddress = undefined,
    len: u8 = 0,
    err: ?HostName.LookupError = null,

    fn release(self: *LookupJob) void {
        if (self.refs.fetchSub(1, .acq_rel) == 1) {
            std.heap.c_allocator.destroy(self);
        }
    }

    fn run(self: *LookupJob) void {
        defer self.release();
        defer _ = std.c.close(self.write_fd);
        defer self.done.store(true, .release);

        var port_buf: [8]u8 = undefined;
        const port_z = std.mem.printSentinel(&port_buf, "{d}", .{self.port}, 0) catch unreachable;
        const hints: std.posix.addrinfo = .{
            .flags = .{ .NUMERICSERV = true, .ADDRCONFIG = true },
            .family = std.posix.AF.UNSPEC,
            .socktype = std.posix.SOCK.STREAM,
            .protocol = std.posix.IPPROTO.TCP,
            .canonname = null,
            .addr = null,
            .addrlen = 0,
            .next = null,
        };
        var res: ?*std.posix.addrinfo = null;
        const rc = std.posix.system.getaddrinfo(@ptrCast(&self.host_z), port_z.ptr, &hints, &res);
        if (rc != @as(std.posix.system.EAI, @fromBackingInt(@intCast(0)))) {
            self.err = switch (rc) {
                .ADDRFAMILY, .FAMILY => error.AddressFamilyUnsupported,
                .AGAIN, .FAIL => error.NameServerFailure,
                .MEMORY => error.SystemResources,
                .NODATA, .NONAME => error.UnknownHostName,
                else => error.Unexpected,
            };
            return;
        }
        defer if (res) |some| std.posix.system.freeaddrinfo(some);

        var it = res;
        while (it) |info| : (it = info.next) {
            if (self.len >= max_resolved) break;
            const addr = info.addr orelse continue;
            if (addr.family == std.posix.AF.INET) {
                const in: *const std.posix.sockaddr.in = @ptrCast(@alignCast(addr));
                const bytes: *const [4]u8 = @ptrCast(&in.addr);
                self.addrs[self.len] = .{ .ip4 = .{
                    .bytes = bytes.*,
                    .port = std.mem.bigToNative(u16, in.port),
                } };
                self.len += 1;
            } else if (addr.family == std.posix.AF.INET6) {
                const in6: *const std.posix.sockaddr.in6 = @ptrCast(@alignCast(addr));
                self.addrs[self.len] = .{ .ip6 = .{
                    .bytes = in6.addr,
                    .port = std.mem.bigToNative(u16, in6.port),
                    .flow = in6.flowinfo,
                    .interface = .{ .index = in6.scope_id },
                } };
                self.len += 1;
            }
        }
        if (self.len == 0) self.err = error.NoAddressReturned;
    }
};

fn resolveHost(
    io: Io,
    host_name: HostName,
    port: u16,
    out: *[max_resolved]Io.net.IpAddress,
) HostName.LookupError![]Io.net.IpAddress {
    const fds = Io.Threaded.pipe2(.{ .CLOEXEC = true }) catch return error.SystemResources;
    const read_file: Io.File = .{ .handle = fds[0], .flags = .{ .nonblocking = false } };
    defer read_file.close(io);

    const job = std.heap.c_allocator.create(LookupJob) catch {
        _ = std.c.close(fds[1]);
        return error.SystemResources;
    };
    job.* = .{ .write_fd = fds[1], .host_z = undefined, .port = port };
    @memcpy(job.host_z[0..host_name.bytes.len], host_name.bytes);
    job.host_z[host_name.bytes.len] = 0;

    const thread = std.Thread.spawn(.{}, LookupJob.run, .{job}) catch {
        _ = std.c.close(fds[1]);
        std.heap.c_allocator.destroy(job);
        return error.SystemResources;
    };
    thread.detach();
    defer job.release();

    return awaitLookup(io, read_file, job, out);
}

fn awaitLookup(
    io: Io,
    read_file: Io.File,
    job: *const LookupJob,
    out: *[max_resolved]Io.net.IpAddress,
) HostName.LookupError![]Io.net.IpAddress {
    var byte: [1]u8 = undefined;
    _ = read_file.readStreaming(io, &.{&byte}) catch |err| switch (err) {
        error.EndOfStream => {},
        error.Canceled => return error.Canceled,
        else => return error.NameServerFailure,
    };
    assert(job.done.load(.acquire));
    if (job.err) |e| return e;
    const count: usize = job.len;
    @memcpy(out[0..count], job.addrs[0..count]);
    return out[0..count];
}

/// Enables TCP keepalives, sends small writes without delay, and caps
/// outbound retransmit stalls on `fd`.
fn configureTcpSocket(fd: Io.net.Socket.Handle) void {
    setSockOptInt(fd, std.c.SOL.SOCKET, std.c.SO.KEEPALIVE, 1);
    setTcpOptInt(fd, std.c.TCP.NODELAY, 1);
    if (builtin.os.tag.isDarwin()) {
        setTcpOptInt(fd, std.c.TCP.KEEPALIVE, keepalive_idle_s);
        setTcpOptInt(fd, std.c.TCP.KEEPINTVL, keepalive_interval_s);
        setTcpOptInt(fd, std.c.TCP.KEEPCNT, keepalive_count);
        setTcpOptInt(fd, std.c.TCP.RXT_CONNDROPTIME, retransmit_timeout_s);
    } else if (builtin.os.tag == .linux) {
        setTcpOptInt(fd, std.c.TCP.KEEPIDLE, keepalive_idle_s);
        setTcpOptInt(fd, std.c.TCP.KEEPINTVL, keepalive_interval_s);
        setTcpOptInt(fd, std.c.TCP.KEEPCNT, keepalive_count);
        setTcpOptInt(fd, std.c.TCP.USER_TIMEOUT, retransmit_timeout_s * std.time.ms_per_s);
    }
}

const ProbeResult = enum {
    alive,
    buffered_data,
    eof,
    unexpected_data,
    socket_error,
    unfinished_response,
};

/// Checks whether an idle pooled connection can carry a new request. Discards
/// the rest of a response that ended early, for which it waits until
/// `Client.max_tail_wait` after that response. Otherwise it does not wait.
/// Any buffered bytes, EOF, unread kernel bytes (such as a server TLS
/// close_notify), or socket error marks the connection stale so a fresh one
/// is dialed.
fn probeConnection(conn: *Connection) Io.Cancelable!ProbeResult {
    if (conn.tail) |tail| {
        const finished = conn.discardTail(tail) catch |err| switch (err) {
            error.Canceled => |e| return e,
            error.EndOfStream => return .eof,
            error.ReadFailed => return .socket_error,
        };
        if (!finished) return .unfinished_response;
    }
    if (conn.stream_reader.interface.bufferedLen() > 0) return .buffered_data;
    if (conn.protocol == .tls) {
        const tc: *const TlsConn = @alignCast(@fieldParentPtr("connection", conn));
        if (tc.tls_stream.hasBufferedInput()) return .buffered_data;
    }
    var byte: [1]u8 = undefined;
    const now: Io.Timeout = .{ .duration = .{ .raw = .zero, .clock = .awake } };
    const len = conn.readSocket(&byte, now) catch |err| switch (err) {
        error.Canceled => |e| return e,
        error.Timeout => return .alive,
        error.ReadFailed => return .socket_error,
    };
    return if (len == 0) .eof else .unexpected_data;
}

pub const Connection = struct {
    client: *Client,
    stream_reader: Io.net.Stream.Reader,
    stream_writer: Io.net.Stream.Writer,
    pool_node: std.DoublyLinkedList.Node = .{},
    idle_since: Io.Timestamp = .zero,
    port: u16,
    host_buf: [HostName.max_len]u8,
    host_len: u16,
    protocol: Protocol,
    closing: bool = false,
    reused: bool = false,
    /// The body state of a response that ended early, until its rest is discarded.
    tail: ?std.http.Reader.State = null,

    pub fn host(self: *const Connection) HostName {
        return .{ .bytes = self.host_buf[0..self.host_len] };
    }

    pub fn reader(self: *Connection) *Reader {
        return switch (self.protocol) {
            .plain => &self.stream_reader.interface,
            .tls => {
                const tc: *TlsConn = @alignCast(@fieldParentPtr("connection", self));
                return &tc.tls_stream.reader;
            },
        };
    }

    pub fn writer(self: *Connection) *Writer {
        return switch (self.protocol) {
            .plain => &self.stream_writer.interface,
            .tls => {
                const tc: *TlsConn = @alignCast(@fieldParentPtr("connection", self));
                return &tc.tls_stream.writer;
            },
        };
    }

    pub fn flush(self: *Connection) Writer.Error!void {
        if (self.protocol == .tls) {
            const tc: *TlsConn = @alignCast(@fieldParentPtr("connection", self));
            try tc.tls_stream.writer.flush();
        }
        try self.stream_writer.interface.flush();
    }

    /// Returns the transport error behind `error.ReadFailed` or
    /// `error.WriteFailed`, or `err` itself.
    pub fn cause(self: *const Connection, err: anyerror) anyerror {
        return switch (err) {
            error.ReadFailed => self.getReadError() orelse err,
            error.WriteFailed => self.getWriteError() orelse err,
            else => err,
        };
    }

    /// Marks `connection` closing and returns the underlying transport cause.
    pub fn unwrapError(connection: ?*Connection, err: anyerror) anyerror {
        if (connection) |conn| {
            conn.closing = true;
            return conn.cause(err);
        }
        return err;
    }

    pub fn getReadError(self: *const Connection) ?anyerror {
        return switch (self.protocol) {
            .plain => self.stream_reader.err,
            .tls => {
                const tc: *const TlsConn = @alignCast(@fieldParentPtr("connection", self));
                if (tc.tls_stream.read_err) |err| return err;
                return self.stream_reader.err orelse self.stream_writer.err;
            },
        };
    }

    pub fn getWriteError(self: *const Connection) ?anyerror {
        return switch (self.protocol) {
            .plain => self.stream_writer.err,
            .tls => {
                const tc: *const TlsConn = @alignCast(@fieldParentPtr("connection", self));
                if (tc.tls_stream.write_err) |err| return err;
                return self.stream_writer.err orelse self.stream_reader.err;
            },
        };
    }

    /// Reads from the socket, past the buffer of `stream_reader`. Returns 0 at
    /// the end of the stream.
    fn readSocket(
        self: *Connection,
        dest: []u8,
        timeout: Io.Timeout,
    ) (Io.Cancelable || error{ Timeout, ReadFailed })!usize {
        assert(dest.len > 0);
        const io = self.client.io;
        var data: [1][]u8 = .{dest};
        var storage: [1]Io.Operation.Storage = undefined;
        var batch: Io.Batch = .init(&storage);
        batch.addAt(0, .{ .net_read = .{
            .socket_handle = self.stream_reader.stream.socket.handle,
            .data = &data,
        } });
        const waited = batch.awaitConcurrent(io, timeout);
        batch.cancel(io);
        waited catch |err| switch (err) {
            error.Canceled => |e| return e,
            error.Timeout => {},
            error.ConcurrencyUnavailable => return error.ReadFailed,
        };
        const completion = batch.next() orelse return error.Timeout;
        const read = completion.result.net_read catch return error.ReadFailed;
        return read.data_len;
    }

    /// Discards the rest of a response that ended early. Returns false when it
    /// does not arrive in time, is malformed, or does not fit in the read buffer.
    fn discardTail(self: *Connection, tail: std.http.Reader.State) (Io.Cancelable || Reader.Error)!bool {
        const deadline: Io.Timeout = .{ .deadline = .{
            .raw = self.idle_since.addDuration(self.client.max_tail_wait),
            .clock = .awake,
        } };
        const in = &self.stream_reader.interface;
        while (true) {
            switch (self.takeTail(tail)) {
                .complete => return true,
                .malformed => return false,
                .partial => {},
            }
            if (self.protocol == .tls) {
                const tc: *TlsConn = @alignCast(@fieldParentPtr("connection", self));
                if (tc.tls_stream.reader.bufferedLen() == read_buffer_len) return false;
                if (try tc.tls_stream.fillBuffered()) continue;
                assert(in.bufferedLen() == 0);
            }
            if (in.bufferedLen() == in.buffer.len) return false;
            try in.rebase(in.bufferedLen() + 1);
            const len = self.readSocket(in.buffer[in.end..], deadline) catch |err| switch (err) {
                error.Timeout => return false,
                error.Canceled, error.ReadFailed => |e| return e,
            };
            if (len == 0) return error.EndOfStream;
            in.end += len;
        }
    }

    /// Consumes the rest of a response that ended early if all of it is
    /// buffered. Otherwise consumes nothing.
    fn takeTail(self: *Connection, tail: std.http.Reader.State) enum { complete, partial, malformed } {
        const in = self.reader();
        var window: Reader = .fixed(in.buffered());
        var http_reader: std.http.Reader = .{
            .in = &window,
            .interface = undefined,
            .state = .received_head,
            .max_head_len = read_buffer_len,
            .side = .response,
        };
        const body = switch (tail) {
            .body_remaining_content_length => |len| http_reader.bodyReader(&.{}, .none, len),
            .body_remaining_chunk_len => http_reader.bodyReader(&.{}, .chunked, null),
            .ready, .received_head, .body_none, .closing => unreachable,
        };
        http_reader.state = tail;
        // ziglint-ignore: Z026
        _ = body.discardRemaining() catch {};
        if (http_reader.state != .ready) {
            const err = http_reader.body_err orelse return .partial;
            return if (err == error.HttpChunkInvalid) .malformed else .partial;
        }
        in.toss(window.seek);
        self.tail = null;
        return .complete;
    }

    fn destroy(self: *Connection, io: Io) void {
        const sock = self.stream_reader.stream;
        const gpa = self.client.allocator;
        switch (self.protocol) {
            .plain => {
                const pc: *PlainConn = @alignCast(@fieldParentPtr("connection", self));
                sock.close(io);
                gpa.destroy(pc);
            },
            .tls => {
                const tc: *TlsConn = @alignCast(@fieldParentPtr("connection", self));
                tc.tls_stream.deinit();
                sock.close(io);
                gpa.destroy(tc);
            },
        }
    }
};

const PlainConn = struct {
    connection: Connection,
    read_buf: [read_buffer_len]u8,
    write_buf: [write_buffer_len]u8,

    fn create(client: *Client, host_name: HostName, port: u16, stream: Io.net.Stream) Allocator.Error!*Connection {
        const pc = try client.allocator.create(PlainConn);
        pc.connection = .{
            .client = client,
            .stream_reader = stream.reader(client.io, &pc.read_buf),
            .stream_writer = stream.writer(client.io, &pc.write_buf),
            .port = port,
            .host_buf = undefined,
            .host_len = @intCast(host_name.bytes.len),
            .protocol = .plain,
        };
        @memcpy(pc.connection.host_buf[0..host_name.bytes.len], host_name.bytes);
        return &pc.connection;
    }
};

const TlsConn = struct {
    connection: Connection,
    socket_read_buf: [read_buffer_len]u8,
    socket_write_buf: [write_buffer_len]u8,
    tls_read_buf: [read_buffer_len]u8,
    tls_write_buf: [write_buffer_len]u8,
    tls_stream: tls.Stream,

    fn create(
        client: *Client,
        trust: *const tls.TrustStore,
        host_name: HostName,
        port: u16,
        stream: Io.net.Stream,
    ) (Allocator.Error || tls.Stream.InitError || StreamError)!*Connection {
        const tc = try client.allocator.create(TlsConn);
        errdefer client.allocator.destroy(tc);

        tc.connection = .{
            .client = client,
            .stream_reader = stream.reader(client.io, &tc.socket_read_buf),
            .stream_writer = stream.writer(client.io, &tc.socket_write_buf),
            .port = port,
            .host_buf = undefined,
            .host_len = @intCast(host_name.bytes.len),
            .protocol = .tls,
        };
        @memcpy(tc.connection.host_buf[0..host_name.bytes.len], host_name.bytes);

        const span = trace.begin("http.tls");
        defer span.end();
        tc.tls_stream.init(
            trust,
            host_name.bytes,
            &tc.connection.stream_reader.interface,
            &tc.connection.stream_writer.interface,
            &tc.tls_read_buf,
            &tc.tls_write_buf,
        ) catch |err| {
            // tls_stream.init runs errdefer deinit() on failure, leaving tls_stream undefined.
            if (err == error.ReadFailed or err == error.WriteFailed) {
                if (tc.connection.stream_reader.err) |e| return e;
                if (tc.connection.stream_writer.err) |e| return e;
            }
            return err;
        };
        return &tc.connection;
    }
};

pub const Request = struct {
    client: *Client,
    connection: ?*Connection,
    reused: bool = false,
    method: Method,
    uri: Uri,
    content_type: ?[]const u8,
    extra_headers: []const Header,
    reader: std.http.Reader,
    response_transfer_encoding: std.http.TransferEncoding = .none,
    response_content_length: ?u64 = null,
    response_truncated: bool = false,
    response_ended_early: bool = false,
    phase: Phase = .idle,

    const Phase = enum { idle, sent, received };

    pub const ReceiveHeadError = std.http.Reader.HeadError || ResponseHead.ParseError || error{
        HttpContentEncodingUnsupported,
        TooManyInformationalResponses,
    };

    pub fn deinit(self: *Request) void {
        if (self.connection) |conn| {
            const bodyless = self.method == .HEAD or
                (self.response_transfer_encoding == .none and self.response_content_length == 0);
            conn.closing = conn.closing or switch (self.reader.state) {
                .ready => self.phase == .sent,
                .received_head => !bodyless,
                .body_remaining_content_length, .body_remaining_chunk_len => !self.response_ended_early,
                .body_none, .closing => true,
            };
            conn.tail = switch (self.reader.state) {
                .body_remaining_content_length, .body_remaining_chunk_len => self.reader.state,
                .ready, .received_head, .body_none, .closing => null,
            };
            self.client.releaseConnection(conn);
        }
        self.* = undefined;
    }

    pub fn sendBodiless(self: *Request) Writer.Error!void {
        try self.sendBody(if (self.method.requestHasBody()) "" else null);
    }

    fn sendBody(self: *Request, body: ?[]const u8) Writer.Error!void {
        assert(self.phase == .idle);
        const span = trace.begin("http.send_body");
        defer span.end();
        const conn = self.connection.?;
        errdefer conn.closing = true;
        self.phase = .sent;
        try self.writeHead(if (body) |b| b.len else null);
        if (body) |b| if (b.len > 0) try conn.writer().writeAll(b);
        try conn.flush();
    }

    pub fn sendBodyComplete(self: *Request, body: []const u8) Writer.Error!void {
        try self.sendBody(body);
    }

    pub fn receiveHead(self: *Request) ReceiveHeadError!Response {
        assert(self.phase == .sent);
        const span = trace.begin("http.wait_headers");
        defer span.end();
        const conn = self.connection.?;
        errdefer conn.closing = true;
        for (0..informational_responses_max) |_| {
            const head_bytes = try self.reader.receiveHead();
            const head = try ResponseHead.parse(head_bytes);
            if (head.status.class() == .informational) {
                self.reader.state = .ready;
                continue;
            }
            if (!head.keep_alive or (head.transfer_encoding != .none and head.content_length != null)) {
                conn.closing = true;
            }
            if (head.content_encoding != .identity) return error.HttpContentEncodingUnsupported;

            const has_no_body = self.method == .HEAD or head.status == .no_content or head.status == .not_modified;
            self.response_transfer_encoding = if (has_no_body) .none else head.transfer_encoding;
            self.response_content_length = if (has_no_body) 0 else head.content_length;
            if (self.response_transfer_encoding == .none and self.response_content_length == null) {
                conn.closing = true;
            }
            self.response_truncated = false;
            self.phase = .received;
            return .{ .request = self, .head = head };
        }
        return error.TooManyInformationalResponses;
    }

    fn writeHead(self: *Request, content_length: ?u64) Writer.Error!void {
        const conn = self.connection.?;
        const w = conn.writer();
        try w.writeAll(@tagName(self.method));
        try w.writeByte(' ');
        try self.uri.writeToStream(w, .{ .path = true, .query = true });
        try w.writeAll(" HTTP/1.1\r\n");

        try w.writeAll("host: ");
        const host_bytes = conn.host().bytes;
        const ipv6 = std.mem.findScalar(u8, host_bytes, ':') != null;
        if (ipv6) try w.writeByte('[');
        try w.writeAll(host_bytes);
        if (ipv6) try w.writeByte(']');
        if (self.uri.port) |port| try w.print(":{d}", .{port});
        try w.writeAll("\r\n");
        if (!hasHeader(self.extra_headers, "user-agent")) {
            try w.writeAll("user-agent: jig\r\n");
        }
        try w.writeAll("connection: keep-alive\r\naccept-encoding: identity\r\n");
        if (self.content_type) |value| {
            var vecs: [3][]const u8 = .{ "content-type: ", value, "\r\n" };
            try w.writeVecAll(&vecs);
        }
        if (content_length) |len| {
            try w.print("content-length: {d}\r\n", .{len});
        }
        for (self.extra_headers) |header| {
            var vecs: [4][]const u8 = .{ header.name, ": ", header.value, "\r\n" };
            try w.writeVecAll(&vecs);
        }
        try w.writeAll("\r\n");
    }
};

pub const Response = struct {
    request: *Request,
    head: ResponseHead,

    pub const BodyError = std.http.Reader.BodyError || error{HttpBodyTruncated};

    pub fn reader(self: *Response, transfer_buffer: []u8) *Reader {
        const body = self.request.reader.bodyReader(
            transfer_buffer,
            self.request.response_transfer_encoding,
            self.request.response_content_length,
        );
        if (self.request.response_transfer_encoding == .none and self.request.response_content_length != null) {
            body.vtable = &.{
                .stream = checkedContentLengthStream,
                .discard = checkedContentLengthDiscard,
            };
        }
        return body;
    }

    pub fn bodyErr(self: *const Response) ?BodyError {
        if (self.request.response_truncated) return error.HttpBodyTruncated;
        return self.request.reader.body_err;
    }

    /// Marks the response as complete although its body has not ended, for a
    /// body format with its own end marker. The connection returns to the pool
    /// without waiting for the rest of the body. The next request discards the
    /// rest, or opens a new connection if it does not arrive in time.
    pub fn endEarly(self: *Response) void {
        self.request.response_ended_early = true;
    }
};

pub fn isValidUriComponent(component: Uri.Component) bool {
    const bytes = switch (component) {
        .raw => |s| s,
        .percent_encoded => |s| s,
    };
    for (bytes) |byte| {
        if (byte < 0x21 or byte == 0x7f) return false;
    }
    return true;
}

/// Whether `headers` contains a header matching `name` case-insensitively.
pub fn hasHeader(headers: []const Header, name: []const u8) bool {
    for (headers) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, name)) return true;
    }
    return false;
}

fn isManagedHeader(name: []const u8) bool {
    return std.ascii.eqlIgnoreCase(name, "host") or
        std.ascii.eqlIgnoreCase(name, "content-length") or
        std.ascii.eqlIgnoreCase(name, "transfer-encoding") or
        std.ascii.eqlIgnoreCase(name, "connection") or
        std.ascii.eqlIgnoreCase(name, "accept-encoding");
}

fn checkedContentLength(io_r: *Reader, w: ?*Writer, limit: Io.Limit) Reader.StreamError!usize {
    const reader: *std.http.Reader = @alignCast(@fieldParentPtr("interface", io_r));
    if (reader.state == .ready) return error.EndOfStream;
    const remaining_ptr = &reader.state.body_remaining_content_length;
    const remaining = remaining_ptr.*;
    const capped = limit.min(.limited64(remaining));
    const n = (if (w) |dst| reader.in.stream(dst, capped) else reader.in.discard(capped)) catch |err| switch (err) {
        error.EndOfStream => {
            const req: *Request = @alignCast(@fieldParentPtr("reader", reader));
            req.response_truncated = true;
            return error.ReadFailed;
        },
        else => |e| return e,
    };
    if (n == remaining) reader.state = .ready else remaining_ptr.* = remaining - n;
    return n;
}

fn checkedContentLengthStream(io_r: *Reader, w: *Writer, limit: Io.Limit) Reader.StreamError!usize {
    return checkedContentLength(io_r, w, limit);
}

fn checkedContentLengthDiscard(io_r: *Reader, limit: Io.Limit) Reader.Error!usize {
    return checkedContentLength(io_r, null, limit) catch |err| switch (err) {
        error.WriteFailed => unreachable,
        error.ReadFailed, error.EndOfStream => |e| return e,
    };
}

pub fn isToken(text: []const u8) bool {
    if (text.len == 0) return false;
    for (text) |c| {
        if (!std.ascii.isAlphanumeric(c) and
            std.mem.findScalar(u8, "!#$%&'*+-.^_`|~", c) == null)
        {
            return false;
        }
    }
    return true;
}

pub fn isValue(text: []const u8) bool {
    for (text) |c| {
        if ((c < 0x20 and c != '\t') or c == 0x7f) return false;
    }
    return true;
}

pub fn sameOrigin(a: Uri, b: Uri) bool {
    const scheme_a = canonicalOriginScheme(a.scheme);
    const scheme_b = canonicalOriginScheme(b.scheme);
    if (scheme_a != scheme_b) return false;
    if (scheme_a == .other and !std.ascii.eqlIgnoreCase(a.scheme, b.scheme)) return false;
    var buffers: [2][256]u8 = undefined;
    const host_a = (a.host orelse return false).toRaw(&buffers[0]) catch return false;
    const host_b = (b.host orelse return false).toRaw(&buffers[1]) catch return false;
    return std.ascii.eqlIgnoreCase(host_a, host_b) and portOf(a) == portOf(b);
}

fn canonicalOriginScheme(scheme: []const u8) enum { http, https, other } {
    if (std.ascii.eqlIgnoreCase(scheme, "https") or std.ascii.eqlIgnoreCase(scheme, "wss")) return .https;
    if (std.ascii.eqlIgnoreCase(scheme, "http") or std.ascii.eqlIgnoreCase(scheme, "ws")) return .http;
    return .other;
}

fn portOf(uri: Uri) ?u16 {
    return uri.port orelse switch (canonicalOriginScheme(uri.scheme)) {
        .https => 443,
        .http => 80,
        .other => null,
    };
}

pub const Diagnostics = struct {
    buffer: [1024]u8 = undefined,
    len: usize = 0,
    retryable: bool = false,
    retry_after_ms: ?u64 = null,

    pub fn message(self: *const Diagnostics) []const u8 {
        return self.buffer[0..self.len];
    }

    pub fn print(self: *Diagnostics, comptime fmt: []const u8, args: anytype) void {
        var writer: Writer = .fixed(&self.buffer);
        // ziglint-ignore: Z026
        writer.print(fmt, args) catch {};
        self.len = writer.end;
    }

    pub fn failWith(
        self: *Diagnostics,
        comptime err: anytype,
        comptime fmt: []const u8,
        args: anytype,
    ) @TypeOf(err) {
        self.print(fmt, args);
        return err;
    }

    pub fn fail(self: *Diagnostics, comptime fmt: []const u8, args: anytype) error{Provider} {
        return self.failWith(error.Provider, fmt, args);
    }

    pub fn failRetryable(self: *Diagnostics, comptime fmt: []const u8, args: anytype) error{Provider} {
        self.retryable = true;
        return self.fail(fmt, args);
    }

    pub fn httpError(self: *Diagnostics, err: anyerror) error{ Aborted, Http, OutOfMemory } {
        return switch (err) {
            error.Canceled => error.Aborted,
            error.OutOfMemory => error.OutOfMemory,
            else => {
                self.retryable = isRetryableTransport(err);
                self.print("{s}", .{@errorName(err)});
                return error.Http;
            },
        };
    }

    fn isRetryableTransport(err: anyerror) bool {
        return switch (err) {
            error.HttpConnectionClosing,
            error.HttpRequestTruncated,
            error.HttpChunkTruncated,
            error.HttpBodyTruncated,
            error.TlsConnectionTruncated,
            error.EndOfStream,
            error.ConnectionResetByPeer,
            error.BrokenPipe,
            error.SocketUnconnected,
            error.AddressUnavailable,
            error.ConnectionRefused,
            error.ConnectionTimedOut,
            error.Timeout,
            error.NameServerFailure,
            error.TemporaryNameServerFailure,
            error.NetworkDown,
            error.NetworkUnreachable,
            error.HostUnreachable,
            error.ReadFailed,
            error.WriteFailed,
            error.ProxyUnavailable,
            error.Unexpected,
            => true,
            else => false,
        };
    }
};

const testing = std.testing;

fn listenLoopback(io: Io) !Io.net.Server {
    const addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    return addr.listen(io, .{ .reuse_address = true });
}

fn fetchBody(client: *Client, url: []const u8, expect_reused: ?bool) ![]u8 {
    var req = try client.request(.GET, try Uri.parse(url), .{});
    defer req.deinit();
    if (expect_reused) |want| try testing.expectEqual(want, req.reused);
    try req.sendBodiless();
    var resp = try req.receiveHead();
    try testing.expectEqual(Status.ok, resp.head.status);
    var transfer: [1024]u8 = undefined;
    return resp.reader(&transfer).allocRemaining(testing.allocator, .limited(256));
}

const TestTlsConn = struct {
    io: Io,
    stream: Io.net.Stream,
    r_buf: [4096]u8 = undefined,
    w_buf: [4096]u8 = undefined,
    reader: Io.net.Stream.Reader = undefined,
    writer: Io.net.Stream.Writer = undefined,
    srv: tls.TestServer = undefined,

    fn accept(self: *TestTlsConn, listener: *Io.net.Server, io: Io) !void {
        self.* = .{ .io = io, .stream = try listener.accept(io) };
        errdefer self.stream.close(io);
        self.reader = self.stream.reader(io, &self.r_buf);
        self.writer = self.stream.writer(io, &self.w_buf);
        try self.srv.init(tls.test_p384_leaf_pem, tls.test_p384_key_pem);
        errdefer self.srv.deinit();
        try self.srv.accept(&self.reader.interface, &self.writer.interface);
    }

    fn deinit(self: *TestTlsConn) void {
        self.srv.deinit();
        self.stream.close(self.io);
        self.* = undefined;
    }

    fn readUntil(self: *TestTlsConn, buf: []u8, needle: []const u8) ![]const u8 {
        var got: usize = 0;
        while (std.mem.find(u8, buf[0..got], needle) == null) {
            const n = try self.srv.readSome(&self.reader.interface, &self.writer.interface, buf[got..]);
            if (n == 0) break;
            got += n;
        }
        return buf[0..got];
    }

    fn writeAll(self: *TestTlsConn, data: []const u8) !void {
        try self.srv.writeAll(&self.writer.interface, data);
    }

    fn closeNotify(self: *TestTlsConn) !void {
        try self.srv.closeNotify(&self.writer.interface);
    }
};

const TestPlainConn = struct {
    io: Io,
    stream: Io.net.Stream,
    r_buf: [4096]u8 = undefined,
    w_buf: [4096]u8 = undefined,
    reader: Io.net.Stream.Reader = undefined,
    writer: Io.net.Stream.Writer = undefined,

    fn accept(self: *TestPlainConn, listener: *Io.net.Server, io: Io) !void {
        self.* = .{ .io = io, .stream = try listener.accept(io) };
        self.reader = self.stream.reader(io, &self.r_buf);
        self.writer = self.stream.writer(io, &self.w_buf);
    }

    fn deinit(self: *TestPlainConn) void {
        self.stream.close(self.io);
        self.* = undefined;
    }

    fn readUntil(self: *TestPlainConn, buf: []u8, needle: []const u8) ![]const u8 {
        var got: usize = 0;
        while (std.mem.find(u8, buf[0..got], needle) == null) {
            const n = try self.reader.interface.readSliceShort(buf[got..][0..1]);
            if (n == 0) break;
            got += n;
        }
        return buf[0..got];
    }

    fn writeAll(self: *TestPlainConn, data: []const u8) !void {
        try self.writer.interface.writeAll(data);
        try self.writer.interface.flush();
    }
};

test "http.Client performs GET and POST over plain HTTP with keep-alive reuse" {
    const io = testing.io;
    var listener = try listenLoopback(io);
    defer listener.deinit(io);
    const port = listener.socket.address.getPort();

    const Server = struct {
        fn run(l: *Io.net.Server, io_arg: Io, accepted_count: *u32) !void {
            var conn = try l.accept(io_arg);
            defer conn.close(io_arg);
            accepted_count.* += 1;

            var r_buf: [4096]u8 = undefined;
            var w_buf: [4096]u8 = undefined;
            var s_reader = conn.reader(io_arg, &r_buf);
            var s_writer = conn.writer(io_arg, &w_buf);
            var srv: std.http.Server = .init(&s_reader.interface, &s_writer.interface);

            var req1 = try srv.receiveHead();
            try testing.expectEqual(Method.GET, req1.head.method);
            try testing.expectEqualStrings("/ping?x=1", req1.head.target);
            try req1.respond("pong", .{ .status = .ok });

            var req2 = try srv.receiveHead();
            try testing.expectEqual(Method.POST, req2.head.method);
            var body_buf: [64]u8 = undefined;
            const body_r = req2.readerExpectNone(&body_buf);
            const got = try body_r.allocRemaining(testing.allocator, .limited(64));
            defer testing.allocator.free(got);
            try testing.expectEqualStrings("hello", got);

            var resp_buf: [128]u8 = undefined;
            var resp = try req2.respondStreaming(&resp_buf, .{ .respond_options = .{ .status = .ok } });
            try resp.writer.writeAll("chunk-1\n");
            try resp.flush();
            try resp.writer.writeAll("chunk-2\n");
            try resp.end();
        }
    };

    var accepted_count: u32 = 0;
    var task = try io.concurrent(Server.run, .{ &listener, io, &accepted_count });
    defer task.cancel(io) catch {};

    var client: Client = .{ .allocator = testing.allocator, .io = io };
    defer client.deinit();

    var url_buf: [64]u8 = undefined;
    const url1 = try std.mem.print(&url_buf, "http://127.0.0.1:{d}/ping?x=1", .{port});
    {
        const body = try fetchBody(&client, url1, null);
        defer testing.allocator.free(body);
        try testing.expectEqualStrings("pong", body);
    }

    const url2 = try std.mem.print(&url_buf, "http://127.0.0.1:{d}/echo", .{port});
    {
        var req = try client.request(.POST, try Uri.parse(url2), .{
            .content_type = "text/plain",
        });
        defer req.deinit();
        try req.sendBodyComplete("hello");
        var resp = try req.receiveHead();
        try testing.expectEqual(Status.ok, resp.head.status);
        var transfer: [1024]u8 = undefined;
        const body = try resp.reader(&transfer).allocRemaining(testing.allocator, .limited(64));
        defer testing.allocator.free(body);
        try testing.expectEqualStrings("chunk-1\nchunk-2\n", body);
    }

    try task.await(io);
    try testing.expectEqual(@as(u32, 1), accepted_count);
}

test "http.Client connects to an IPv6 address in a URL" {
    const io = testing.io;
    const address: Io.net.IpAddress = .{ .ip6 = .loopback(0) };
    var listener = address.listen(io, .{ .reuse_address = true }) catch return error.SkipZigTest;
    defer listener.deinit(io);

    const Server = struct {
        fn run(l: *Io.net.Server, io_arg: Io) !void {
            var conn: TestPlainConn = undefined;
            try conn.accept(l, io_arg);
            defer conn.deinit();
            var buffer: [4096]u8 = undefined;
            const head = try conn.readUntil(&buffer, "\r\n\r\n");
            const has_host = std.mem.find(u8, head, "ost: [::1]:") != null;
            const reply = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\n";
            try conn.writeAll(if (has_host) reply ++ "ok" else reply ++ "no");
        }
    };
    var task = try io.concurrent(Server.run, .{ &listener, io });
    defer task.cancel(io) catch {};

    var client: Client = .{ .allocator = testing.allocator, .io = io };
    defer client.deinit();
    var url_buffer: [64]u8 = undefined;
    const url = try std.mem.print(&url_buffer, "http://[::1]:{d}/", .{listener.socket.address.getPort()});
    const body = try fetchBody(&client, url, null);
    defer testing.allocator.free(body);
    try testing.expectEqualStrings("ok", body);
    try task.await(io);
}

test "http.Client pools a connection only after a complete response" {
    const io = testing.io;
    var listener = try listenLoopback(io);
    defer listener.deinit(io);
    const port = listener.socket.address.getPort();

    const responses = [_][]const u8{
        "HTTP/1.1 200 OK\r\ncontent-length: 2\r\n\r\nok",
        "HTTP/1.1 200 OK\r\ncontent-length: 2\r\n\r\nok",
        "garbage\r\n\r\n",
    };
    const Server = struct {
        fn run(l: *Io.net.Server, io_arg: Io, accepted: *u32) !void {
            var next: usize = 0;
            while (next < responses.len) {
                var conn = try l.accept(io_arg);
                defer conn.close(io_arg);
                accepted.* += 1;
                var r_buf: [1024]u8 = undefined;
                var w_buf: [1024]u8 = undefined;
                var r = conn.reader(io_arg, &r_buf);
                var w = conn.writer(io_arg, &w_buf);
                requests: while (next < responses.len) {
                    while (true) {
                        // A client that closes without reading its response resets the connection.
                        const line = r.interface.takeDelimiterInclusive('\n') catch |err| switch (err) {
                            error.EndOfStream, error.ReadFailed => break :requests,
                            else => return err,
                        };
                        if (std.mem.eql(u8, line, "\r\n")) break;
                    }
                    const response = responses[next];
                    next += 1;
                    w.interface.writeAll(response) catch break :requests;
                    w.interface.flush() catch break :requests;
                }
            }
        }
    };

    var accepted: u32 = 0;
    var task = try io.concurrent(Server.run, .{ &listener, io, &accepted });
    defer task.cancel(io) catch {};

    var client: Client = .{ .allocator = testing.allocator, .io = io };
    defer client.deinit();
    var url_buf: [64]u8 = undefined;
    const uri: Uri = try .parse(try std.mem.print(&url_buf, "http://127.0.0.1:{d}/", .{port}));

    {
        var req = try client.request(.GET, uri, .{});
        defer req.deinit();
        try req.sendBodiless();
        var resp = try req.receiveHead();
        var transfer: [64]u8 = undefined;
        var body: [2]u8 = undefined;
        try resp.reader(&transfer).readSliceAll(&body);
    }
    try testing.expectEqual(@as(u32, 1), client.pool.inner.free_len);

    {
        var req = try client.request(.GET, uri, .{});
        defer req.deinit();
        try req.sendBodiless();
    }
    try testing.expectEqual(@as(u32, 0), client.pool.inner.free_len);

    {
        var req = try client.request(.GET, uri, .{});
        defer req.deinit();
        try req.sendBodiless();
        try testing.expectError(error.HttpHeadersInvalid, req.receiveHead());
    }
    try testing.expectEqual(@as(u32, 0), client.pool.inner.free_len);

    try task.await(io);
    try testing.expectEqual(@as(u32, 2), accepted);
}

test "http.Client performs HTTPS POST and chunked streaming over P-521 root CA" {
    const io = testing.io;
    var listener = try listenLoopback(io);
    defer listener.deinit(io);
    const port = listener.socket.address.getPort();

    const Server = struct {
        fn run(l: *Io.net.Server, io_arg: Io) !void {
            var conn: TestTlsConn = undefined;
            try conn.accept(l, io_arg);
            defer conn.deinit();

            var req_bytes: [1024]u8 = undefined;
            const req = try conn.readUntil(&req_bytes, "{\"ok\":true}");
            try testing.expectStringStartsWith(req, "POST /v1/messages HTTP/1.1\r\n");
            try testing.expect(std.mem.find(u8, req, "x-test: 1\r\n") != null);
            try conn.writeAll("HTTP/1.1 100 Continue\r\n\r\n" ++
                "HTTP/1.1 200 OK\r\n" ++
                "Content-Type: text/event-stream\r\n" ++
                "Transfer-Encoding: chunked\r\n" ++
                "Connection: close\r\n\r\n" ++
                "d\r\ndata: hello\n\n\r\n" ++
                "0\r\n\r\n");
            try conn.closeNotify();
        }
    };

    var task = try io.concurrent(Server.run, .{ &listener, io });
    defer task.cancel(io) catch {};

    var trust: tls.TrustStore = undefined;
    try trust.initPem(tls.test_p521_root_pem);
    defer trust.deinit(testing.allocator);

    var client: Client = .{
        .allocator = testing.allocator,
        .io = io,
        .custom_trust = &trust,
    };
    defer client.deinit();

    var url_buf: [64]u8 = undefined;
    const url = try std.mem.print(&url_buf, "https://localhost:{d}/v1/messages", .{port});
    var req = try client.request(.POST, try Uri.parse(url), .{
        .content_type = "application/json",
        .extra_headers = &.{.{ .name = "x-test", .value = "1" }},
    });
    defer req.deinit();
    try req.sendBodyComplete("{\"ok\":true}");

    var resp = try req.receiveHead();
    try testing.expectEqual(Status.ok, resp.head.status);
    try testing.expectEqualStrings("text/event-stream", resp.head.content_type.?);

    var transfer: [1024]u8 = undefined;
    const body = try resp.reader(&transfer).allocRemaining(testing.allocator, .limited(256));
    defer testing.allocator.free(body);
    try testing.expectEqualStrings("data: hello\n\n", body);

    try task.await(io);
}

test "http.Client instances share root certificates" {
    const io = testing.io;
    var roots: tls.Roots = .{};
    defer roots.deinit(testing.allocator);
    var first: Client = .{ .allocator = testing.allocator, .io = io, .roots = &roots };
    defer first.deinit();
    var second: Client = .{ .allocator = testing.allocator, .io = io, .roots = &roots };
    defer second.deinit();
    try testing.expectEqual(try first.ensureTrustStore(), try second.ensureTrustStore());
}

test "http.Client rejects CRLF in URI path/query and invalid or managed headers" {
    var client: Client = .{ .allocator = testing.allocator, .io = testing.io };
    defer client.deinit();

    const base_uri: Uri = try .parse("http://127.0.0.1:80/ok");
    var bad_path = base_uri;
    bad_path.path = .{ .percent_encoded = "/a\r\nX-Injected: 1" };
    try testing.expectError(error.InvalidUri, client.request(.GET, bad_path, .{}));

    var bad_query = base_uri;
    bad_query.query = .{ .percent_encoded = "a=1 HTTP/1.1\r\n" };
    try testing.expectError(error.InvalidUri, client.request(.GET, bad_query, .{}));

    try testing.expectError(error.InvalidHeader, client.request(.GET, base_uri, .{
        .extra_headers = &.{.{ .name = "", .value = "1" }},
    }));
    try testing.expectError(error.InvalidHeader, client.request(.GET, base_uri, .{
        .extra_headers = &.{.{ .name = "bad name", .value = "1" }},
    }));
    try testing.expectError(error.InvalidHeader, client.request(.GET, base_uri, .{
        .extra_headers = &.{.{ .name = "Host", .value = "evil.example" }},
    }));
    try testing.expectError(error.InvalidHeader, client.request(.GET, base_uri, .{
        .extra_headers = &.{.{ .name = "Content-Length", .value = "0" }},
    }));
    try testing.expectError(error.InvalidHeader, client.request(.GET, base_uri, .{
        .extra_headers = &.{.{ .name = "x-ok", .value = "a\x00b" }},
    }));
    try testing.expectError(
        error.UnsupportedUriScheme,
        client.request(.GET, try Uri.parse("ftp://127.0.0.1/file"), .{}),
    );
}

test "http.Client replaces default User-Agent when extra_headers provides one" {
    const io = testing.io;
    const addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try addr.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    const port = listener.socket.address.getPort();

    const Server = struct {
        fn run(l: *Io.net.Server, s_io: Io) !void {
            var conn = try l.accept(s_io);
            defer conn.close(s_io);
            var r_buf: [2048]u8 = undefined;
            var w_buf: [1024]u8 = undefined;
            var sr = conn.reader(s_io, &r_buf);
            var sw = conn.writer(s_io, &w_buf);
            var http_srv: std.http.Server = .init(&sr.interface, &sw.interface);

            var req1 = try http_srv.receiveHead();
            var ua_count1: usize = 0;
            var it1 = req1.iterateHeaders();
            while (it1.next()) |h| {
                if (std.ascii.eqlIgnoreCase(h.name, "user-agent")) {
                    ua_count1 += 1;
                    try testing.expectEqualStrings("jig", h.value);
                }
            }
            try testing.expectEqual(@as(usize, 1), ua_count1);
            try req1.respond("ok", .{ .status = .ok });

            var req2 = try http_srv.receiveHead();
            var ua_count2: usize = 0;
            var it2 = req2.iterateHeaders();
            while (it2.next()) |h| {
                if (std.ascii.eqlIgnoreCase(h.name, "user-agent")) {
                    ua_count2 += 1;
                    try testing.expectEqualStrings("custom-agent/1.0", h.value);
                }
            }
            try testing.expectEqual(@as(usize, 1), ua_count2);
            try req2.respond("ok", .{ .status = .ok, .keep_alive = false });
        }
    };

    var task = try io.concurrent(Server.run, .{ &listener, io });
    defer task.cancel(io) catch {};

    var client: Client = .{ .allocator = testing.allocator, .io = io };
    defer client.deinit();

    var url_buf: [64]u8 = undefined;
    const uri: Uri = try .parse(try std.mem.print(&url_buf, "http://127.0.0.1:{d}/ua", .{port}));
    {
        var req = try client.request(.GET, uri, .{});
        defer req.deinit();
        try req.sendBodiless();
        var resp = try req.receiveHead();
        var transfer: [64]u8 = undefined;
        var body: [2]u8 = undefined;
        try resp.reader(&transfer).readSliceAll(&body);
    }
    {
        var req = try client.request(.GET, uri, .{
            .extra_headers = &.{.{ .name = "User-Agent", .value = "custom-agent/1.0" }},
        });
        defer req.deinit();
        try req.sendBodiless();
        var resp = try req.receiveHead();
        var transfer: [64]u8 = undefined;
        var body: [2]u8 = undefined;
        try resp.reader(&transfer).readSliceAll(&body);
    }
    try task.await(io);
}

test "http.Client detects truncated Content-Length and does not block in Request.deinit" {
    const io = testing.io;
    const addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try addr.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    const port = listener.socket.address.getPort();

    const Server = struct {
        fn run(l: *Io.net.Server, io_arg: Io) !void {
            // Connection 1: sends truncated Content-Length body then closes.
            {
                var conn = try l.accept(io_arg);
                defer conn.close(io_arg);
                var r_buf: [1024]u8 = undefined;
                var w_buf: [1024]u8 = undefined;
                var sr = conn.reader(io_arg, &r_buf);
                var sw = conn.writer(io_arg, &w_buf);
                var srv: std.http.Server = .init(&sr.interface, &sw.interface);
                _ = try srv.receiveHead();
                try sw.interface.writeAll("HTTP/1.1 200 OK\r\nContent-Length: 20\r\n\r\nshort");
                try sw.interface.flush();
            }
            // Connection 2: sends headers for an open SSE stream and waits for client close.
            {
                var conn = try l.accept(io_arg);
                defer conn.close(io_arg);
                var r_buf: [1024]u8 = undefined;
                var w_buf: [1024]u8 = undefined;
                var sr = conn.reader(io_arg, &r_buf);
                var sw = conn.writer(io_arg, &w_buf);
                var srv: std.http.Server = .init(&sr.interface, &sw.interface);
                _ = try srv.receiveHead();
                try sw.interface.writeAll(
                    "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nContent-Type: text/event-stream\r\n\r\n",
                );
                try sw.interface.flush();
                // Wait until client closes the socket.
                _ = sr.interface.takeByte() catch {}; // ziglint-ignore: Z026
            }
        }
    };

    var task = try io.concurrent(Server.run, .{ &listener, io });
    defer task.cancel(io) catch {};

    var client: Client = .{ .allocator = testing.allocator, .io = io };
    defer client.deinit();

    var url_buf: [64]u8 = undefined;
    const url = try std.mem.print(&url_buf, "http://127.0.0.1:{d}/test", .{port});
    {
        var req = try client.request(.GET, try Uri.parse(url), .{});
        defer req.deinit();
        try req.sendBodiless();
        var resp = try req.receiveHead();
        var transfer: [64]u8 = undefined;
        try testing.expectError(
            error.ReadFailed,
            resp.reader(&transfer).allocRemaining(testing.allocator, .limited(64)),
        );
        try testing.expectEqual(error.HttpBodyTruncated, resp.bodyErr().?);
    }
    // Request.deinit on unread streaming response must close promptly without draining.
    {
        var req = try client.request(.GET, try Uri.parse(url), .{});
        defer req.deinit();
        try req.sendBodiless();
        const resp = try req.receiveHead();
        try testing.expectEqual(Status.ok, resp.head.status);
    }
    try task.await(io);
}

test "http.Client handles HEAD, 204, unsupported encoding, and too many 1xx responses" {
    const io = testing.io;
    const addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try addr.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    const port = listener.socket.address.getPort();

    const Server = struct {
        fn run(l: *Io.net.Server, io_arg: Io) !void {
            // Connection 1: HEAD + 204 keep-alive reuse.
            {
                var conn = try l.accept(io_arg);
                defer conn.close(io_arg);
                var r_buf: [1024]u8 = undefined;
                var w_buf: [1024]u8 = undefined;
                var sr = conn.reader(io_arg, &r_buf);
                var sw = conn.writer(io_arg, &w_buf);
                var srv: std.http.Server = .init(&sr.interface, &sw.interface);
                _ = try srv.receiveHead();
                try sw.interface.writeAll("HTTP/1.1 200 OK\r\nContent-Length: 999\r\n\r\n");
                try sw.interface.flush();
                _ = try srv.receiveHead();
                try sw.interface.writeAll("HTTP/1.1 204 No Content\r\n\r\n");
                try sw.interface.flush();
            }
            // Connection 2: unsupported gzip encoding.
            {
                var conn = try l.accept(io_arg);
                defer conn.close(io_arg);
                var r_buf: [1024]u8 = undefined;
                var w_buf: [1024]u8 = undefined;
                var sr = conn.reader(io_arg, &r_buf);
                var sw = conn.writer(io_arg, &w_buf);
                var srv: std.http.Server = .init(&sr.interface, &sw.interface);
                _ = try srv.receiveHead();
                try sw.interface.writeAll("HTTP/1.1 200 OK\r\nContent-Encoding: gzip\r\nContent-Length: 0\r\n\r\n");
                try sw.interface.flush();
            }
            // Connection 3: too many 100 Continue responses.
            {
                var conn = try l.accept(io_arg);
                defer conn.close(io_arg);
                var r_buf: [1024]u8 = undefined;
                var w_buf: [1024]u8 = undefined;
                var sr = conn.reader(io_arg, &r_buf);
                var sw = conn.writer(io_arg, &w_buf);
                var srv: std.http.Server = .init(&sr.interface, &sw.interface);
                _ = try srv.receiveHead();
                for (0..informational_responses_max) |_| {
                    try sw.interface.writeAll("HTTP/1.1 100 Continue\r\n\r\n");
                }
                try sw.interface.flush();
            }
        }
    };

    var task = try io.concurrent(Server.run, .{ &listener, io });
    defer task.cancel(io) catch {};

    var client: Client = .{ .allocator = testing.allocator, .io = io };
    defer client.deinit();

    var url_buf: [64]u8 = undefined;
    const url = try std.mem.print(&url_buf, "http://127.0.0.1:{d}/check", .{port});
    {
        var req = try client.request(.HEAD, try Uri.parse(url), .{});
        defer req.deinit();
        try req.sendBodiless();
        const resp = try req.receiveHead();
        try testing.expectEqual(Status.ok, resp.head.status);
    }
    try testing.expectEqual(@as(u32, 1), client.pool.inner.free_len);
    {
        var req = try client.request(.GET, try Uri.parse(url), .{});
        defer req.deinit();
        try req.sendBodiless();
        const resp = try req.receiveHead();
        try testing.expectEqual(Status.no_content, resp.head.status);
    }
    try testing.expectEqual(@as(u32, 1), client.pool.inner.free_len);
    // Close pooled connection so next request opens connection 2.
    while (client.pool.inner.free.popFirst()) |node| {
        const c_conn: *Connection = @alignCast(@fieldParentPtr("pool_node", node));
        client.pool.inner.free_len -= 1;
        c_conn.destroy(io);
    }
    {
        var req = try client.request(.GET, try Uri.parse(url), .{});
        defer req.deinit();
        try req.sendBodiless();
        try testing.expectError(error.HttpContentEncodingUnsupported, req.receiveHead());
    }
    {
        var req = try client.request(.GET, try Uri.parse(url), .{});
        defer req.deinit();
        try req.sendBodiless();
        try testing.expectError(error.TooManyInformationalResponses, req.receiveHead());
    }
    try task.await(io);
}

test "http.Client reuses HTTPS keep-alive connections and rejects truncated close-delimited TLS" {
    const io = testing.io;
    var listener = try listenLoopback(io);
    defer listener.deinit(io);
    const port = listener.socket.address.getPort();

    const Server = struct {
        fn run(l: *Io.net.Server, io_arg: Io, accepted: *u32) !void {
            // Connection 1: two keep-alive requests over one TLS session.
            {
                var conn: TestTlsConn = undefined;
                try conn.accept(l, io_arg);
                defer conn.deinit();
                accepted.* += 1;
                for (0..2) |_| {
                    var req_buf: [512]u8 = undefined;
                    _ = try conn.readUntil(&req_buf, "\r\n\r\n");
                    try conn.writeAll("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok");
                }
                try conn.closeNotify();
            }
            // Connection 2: close-delimited response truncated without close_notify.
            {
                var conn: TestTlsConn = undefined;
                try conn.accept(l, io_arg);
                defer conn.deinit();
                accepted.* += 1;
                var req_buf: [512]u8 = undefined;
                _ = try conn.readUntil(&req_buf, "\r\n\r\n");
                try conn.writeAll("HTTP/1.1 200 OK\r\nConnection: close\r\n\r\npartial");
                // Deliberately close TCP without TLS close_notify.
            }
        }
    };

    var accepted: u32 = 0;
    var task = try io.concurrent(Server.run, .{ &listener, io, &accepted });
    defer task.cancel(io) catch {};

    var trust: tls.TrustStore = undefined;
    try trust.initPem(tls.test_p521_root_pem);
    defer trust.deinit(testing.allocator);

    var client: Client = .{ .allocator = testing.allocator, .io = io, .custom_trust = &trust };
    defer client.deinit();

    var url_buf: [64]u8 = undefined;
    const url = try std.mem.print(&url_buf, "https://localhost:{d}/ka", .{port});
    for (0..2) |_| {
        const body = try fetchBody(&client, url, null);
        defer testing.allocator.free(body);
        try testing.expectEqualStrings("ok", body);
    }
    try testing.expectEqual(@as(u32, 1), accepted);

    // Drop pooled TLS connection so request 3 hits connection 2.
    while (client.pool.inner.free.popFirst()) |node| {
        const c_conn: *Connection = @alignCast(@fieldParentPtr("pool_node", node));
        client.pool.inner.free_len -= 1;
        c_conn.destroy(io);
    }
    {
        var req = try client.request(.GET, try Uri.parse(url), .{});
        defer req.deinit();
        try req.sendBodiless();
        var resp = try req.receiveHead();
        var transfer: [64]u8 = undefined;
        try testing.expectError(
            error.ReadFailed,
            resp.reader(&transfer).allocRemaining(testing.allocator, .limited(64)),
        );
        try testing.expectEqual(error.TlsConnectionTruncated, req.connection.?.cause(error.ReadFailed));
    }
    try task.await(io);
}

fn getSockOptInt(fd: std.c.fd_t, level: i32, optname: u32) !c_int {
    var value: c_int = 0;
    var len: std.c.socklen_t = @sizeOf(c_int);
    if (std.c.getsockopt(fd, level, optname, &value, &len) != 0) return error.Unexpected;
    return value;
}

const oversized_chunk: [read_buffer_len + 1]u8 = @splat('a');

const TailCase = struct {
    /// The parts that follow the first two bytes of the body, each in a new write.
    tail: []const []const u8,
    head: []const u8 = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n2\r\nok",
    reused: bool,
};

fn expectTailReuse(comptime protocol: Protocol, io: Io, case: TailCase) !void {
    var listener = try listenLoopback(io);
    defer listener.deinit(io);
    const port = listener.socket.address.getPort();

    const Peer = switch (protocol) {
        .tls => TestTlsConn,
        .plain => TestPlainConn,
    };
    const Server = struct {
        fn run(l: *Io.net.Server, io_arg: Io, c: TailCase, ended: *Io.Event) !void {
            var first: Peer = undefined;
            try first.accept(l, io_arg);
            defer first.deinit();
            var buf: [512]u8 = undefined;
            _ = try first.readUntil(&buf, "\r\n\r\n");
            try first.writeAll(c.head);
            try ended.wait(io_arg);
            for (c.tail) |part| {
                try first.writeAll(part);
                try io_arg.sleep(.fromMilliseconds(1), .awake);
            }
            var second: Peer = undefined;
            const peer = if (c.reused) &first else blk: {
                try second.accept(l, io_arg);
                break :blk &second;
            };
            defer if (!c.reused) second.deinit();
            _ = try peer.readUntil(&buf, "\r\n\r\n");
            try peer.writeAll("HTTP/1.1 200 OK\r\nContent-Length: 3\r\n\r\ntwo");
        }
    };
    var ended: Io.Event = .unset;
    var task = try io.concurrent(Server.run, .{ &listener, io, case, &ended });
    defer task.cancel(io) catch {};

    var trust: tls.TrustStore = undefined;
    try trust.initPem(tls.test_p521_root_pem);
    defer trust.deinit(testing.allocator);
    var client: Client = .{
        .allocator = testing.allocator,
        .io = io,
        .custom_trust = &trust,
        .max_tail_wait = if (case.reused) .fromSeconds(5) else .fromMilliseconds(100),
    };
    defer client.deinit();

    var url_buf: [64]u8 = undefined;
    const scheme = if (protocol == .tls) "https" else "http";
    const url = try std.mem.print(&url_buf, "{s}://localhost:{d}/", .{ scheme, port });
    {
        var req = try client.request(.GET, try Uri.parse(url), .{});
        defer req.deinit();
        try req.sendBodiless();
        var resp = try req.receiveHead();
        var transfer: [64]u8 = undefined;
        try testing.expectEqualStrings("ok", try resp.reader(&transfer).take(2));
        resp.endEarly();
    }
    ended.set(io);
    const body = try fetchBody(&client, url, case.reused);
    defer testing.allocator.free(body);
    try testing.expectEqualStrings("two", body);
    try task.await(io);
}

test "http.Client discards the rest of a response that ended early before it reuses the connection" {
    const cases = [_]TailCase{
        .{ .tail = &.{"\r\n0\r\n\r\n"}, .reused = true },
        .{ .tail = &.{ "\r", "\n0", "\r\n", "\r\n" }, .reused = true },
        .{ .tail = &.{ "\r\n3\r\nab", "c\r\n0\r\nx: y\r\n", "\r\n" }, .reused = true },
        .{ .tail = &.{ "a", "b" }, .head = "HTTP/1.1 200 OK\r\nContent-Length: 4\r\n\r\nok", .reused = true },
        .{
            .head = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n6\r\nokabc",
            .tail = &.{"d\r\n0\r\n\r\n"},
            .reused = true,
        },
        .{
            .head = "HTTP/1.1 200 OK\r\nContent-Length: 6\r\n\r\nokabc",
            .tail = &.{"d"},
            .reused = true,
        },
        .{ .tail = &.{}, .reused = false },
        .{ .tail = &.{"\r\n0\r\n"}, .reused = false },
        .{ .tail = &.{"\r\nzz\r\n"}, .reused = false },
        .{ .tail = &.{"\r\n4001\r\n" ++ oversized_chunk ++ "\r\n0\r\n\r\n"}, .reused = false },
        .{ .tail = &.{"\r\n0\r\n\r\nextra"}, .reused = false },
    };
    for (cases) |case| {
        errdefer std.debug.print("tail: {d} parts, reused: {}\n", .{ case.tail.len, case.reused });
        try expectTailReuse(.plain, testing.io, case);
        try expectTailReuse(.tls, testing.io, case);
    }
}

test "http.Client discards the rest of a response that arrived before the request without waiting" {
    const io = testing.io;
    var listener = try listenLoopback(io);
    defer listener.deinit(io);
    const Server = struct {
        fn run(l: *Io.net.Server, io_arg: Io, ended: *Io.Event) !void {
            var conn: TestPlainConn = undefined;
            try conn.accept(l, io_arg);
            defer conn.deinit();
            var buf: [512]u8 = undefined;
            _ = try conn.readUntil(&buf, "\r\n\r\n");
            try conn.writeAll("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n2\r\nok");
            try ended.wait(io_arg);
            try conn.writeAll("\r\n0\r\n\r\n");
            _ = try conn.readUntil(&buf, "\r\n\r\n");
            try conn.writeAll("HTTP/1.1 200 OK\r\nContent-Length: 3\r\n\r\ntwo");
        }
    };
    var ended: Io.Event = .unset;
    var task = try io.concurrent(Server.run, .{ &listener, io, &ended });
    defer task.cancel(io) catch {};
    var client: Client = .{ .allocator = testing.allocator, .io = io, .max_tail_wait = .zero };
    defer client.deinit();
    var url_buf: [64]u8 = undefined;
    const url = try std.mem.print(&url_buf, "http://127.0.0.1:{d}/", .{listener.socket.address.getPort()});
    {
        var req = try client.request(.GET, try Uri.parse(url), .{});
        defer req.deinit();
        try req.sendBodiless();
        var resp = try req.receiveHead();
        var transfer: [64]u8 = undefined;
        try testing.expectEqualStrings("ok", try resp.reader(&transfer).take(2));
        resp.endEarly();
    }
    const pooled: *Connection = @alignCast(@fieldParentPtr("pool_node", client.pool.inner.free.last.?));
    try testing.expectEqual(ProbeResult.unfinished_response, try probeConnection(pooled));
    ended.set(io);
    const deadline = Io.Clock.awake.now(io).addDuration(.fromSeconds(5));
    while (try probeConnection(pooled) != .alive) {
        try testing.expect(Io.Clock.awake.now(io).compare(.lt, deadline));
        try Io.sleep(io, .fromMilliseconds(1), .awake);
    }
    const body = try fetchBody(&client, url, true);
    defer testing.allocator.free(body);
    try testing.expectEqualStrings("two", body);
    try task.await(io);
}

test "http.Client closes the connection of a response that is abandoned before its end" {
    const io = testing.io;
    var listener = try listenLoopback(io);
    defer listener.deinit(io);
    const Server = struct {
        fn run(l: *Io.net.Server, io_arg: Io) !void {
            var conn: TestPlainConn = undefined;
            try conn.accept(l, io_arg);
            defer conn.deinit();
            var buf: [512]u8 = undefined;
            _ = try conn.readUntil(&buf, "\r\n\r\n");
            try conn.writeAll("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n2\r\nok");
            try testing.expectEqual(0, (try conn.readUntil(&buf, "\r\n\r\n")).len);
        }
    };
    var task = try io.concurrent(Server.run, .{ &listener, io });
    defer task.cancel(io) catch {};
    var client: Client = .{ .allocator = testing.allocator, .io = io };
    defer client.deinit();
    var url_buf: [64]u8 = undefined;
    const url = try std.mem.print(&url_buf, "http://127.0.0.1:{d}/", .{listener.socket.address.getPort()});
    {
        var req = try client.request(.GET, try Uri.parse(url), .{});
        defer req.deinit();
        try req.sendBodiless();
        var resp = try req.receiveHead();
        var transfer: [64]u8 = undefined;
        try testing.expectEqualStrings("ok", try resp.reader(&transfer).take(2));
    }
    try testing.expectEqual(0, client.pool.inner.free_len);
    try task.await(io);
}

test "http.Client sets TCP keepalive, no delay, and outbound retransmit timeout on connections" {
    const io = testing.io;
    const addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try addr.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    const port = listener.socket.address.getPort();

    const Server = struct {
        fn run(l: *Io.net.Server, io_arg: Io) !void {
            var conn = try l.accept(io_arg);
            defer conn.close(io_arg);
            var r_buf: [512]u8 = undefined;
            var sr = conn.reader(io_arg, &r_buf);
            while ((try sr.interface.takeDelimiter('\n')).?.len > 1) {}
            var w_buf: [256]u8 = undefined;
            var sw = conn.writer(io_arg, &w_buf);
            try sw.interface.writeAll("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok");
            try sw.interface.flush();
        }
    };

    var task = try io.concurrent(Server.run, .{ &listener, io });
    defer task.cancel(io) catch {};

    var client: Client = .{ .allocator = testing.allocator, .io = io };
    defer client.deinit();

    var url_buf: [64]u8 = undefined;
    const url = try std.mem.print(&url_buf, "http://127.0.0.1:{d}/", .{port});
    var req = try client.request(.GET, try Uri.parse(url), .{});
    defer req.deinit();

    const fd = req.connection.?.stream_reader.stream.socket.handle;
    try testing.expect((try getSockOptInt(fd, std.c.SOL.SOCKET, std.c.SO.KEEPALIVE)) != 0);
    try testing.expect((try getSockOptInt(fd, std.c.IPPROTO.TCP, std.c.TCP.NODELAY)) != 0);
    if (builtin.os.tag.isDarwin()) {
        try testing.expectEqual(@as(c_int, 15), try getSockOptInt(fd, std.c.IPPROTO.TCP, std.c.TCP.KEEPALIVE));
        try testing.expectEqual(@as(c_int, 5), try getSockOptInt(fd, std.c.IPPROTO.TCP, std.c.TCP.KEEPINTVL));
        try testing.expectEqual(@as(c_int, 3), try getSockOptInt(fd, std.c.IPPROTO.TCP, std.c.TCP.KEEPCNT));
        try testing.expectEqual(@as(c_int, 30), try getSockOptInt(fd, std.c.IPPROTO.TCP, std.c.TCP.RXT_CONNDROPTIME));
    } else if (builtin.os.tag == .linux) {
        try testing.expectEqual(@as(c_int, 15), try getSockOptInt(fd, std.c.IPPROTO.TCP, std.c.TCP.KEEPIDLE));
        try testing.expectEqual(@as(c_int, 5), try getSockOptInt(fd, std.c.IPPROTO.TCP, std.c.TCP.KEEPINTVL));
        try testing.expectEqual(@as(c_int, 3), try getSockOptInt(fd, std.c.IPPROTO.TCP, std.c.TCP.KEEPCNT));
        try testing.expectEqual(@as(c_int, 30_000), try getSockOptInt(fd, std.c.IPPROTO.TCP, std.c.TCP.USER_TIMEOUT));
    }

    try req.sendBodiless();
    var resp = try req.receiveHead();
    var transfer: [64]u8 = undefined;
    const body = try resp.reader(&transfer).allocRemaining(testing.allocator, .limited(64));
    defer testing.allocator.free(body);
    try testing.expectEqualStrings("ok", body);
    try task.await(io);
}

test "http.Client evicts server-closed idle connection before reuse" {
    const io = testing.io;
    const addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try addr.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    const port = listener.socket.address.getPort();

    const Server = struct {
        fn run(l: *Io.net.Server, io_arg: Io, accepted: *u32, first_closed: *Io.Event) !void {
            {
                var conn = try l.accept(io_arg);
                accepted.* += 1;
                var r_buf: [512]u8 = undefined;
                var sr = conn.reader(io_arg, &r_buf);
                while ((try sr.interface.takeDelimiter('\n')).?.len > 1) {}
                var w_buf: [256]u8 = undefined;
                var sw = conn.writer(io_arg, &w_buf);
                try sw.interface.writeAll("HTTP/1.1 200 OK\r\nContent-Length: 3\r\n\r\none");
                try sw.interface.flush();
                conn.close(io_arg);
                first_closed.set(io_arg);
            }
            {
                var conn = try l.accept(io_arg);
                defer conn.close(io_arg);
                accepted.* += 1;
                var r_buf: [512]u8 = undefined;
                var sr = conn.reader(io_arg, &r_buf);
                while ((try sr.interface.takeDelimiter('\n')).?.len > 1) {}
                var w_buf: [256]u8 = undefined;
                var sw = conn.writer(io_arg, &w_buf);
                try sw.interface.writeAll("HTTP/1.1 200 OK\r\nContent-Length: 3\r\n\r\ntwo");
                try sw.interface.flush();
            }
        }
    };

    var accepted: u32 = 0;
    var first_closed: Io.Event = .unset;
    var task = try io.concurrent(Server.run, .{ &listener, io, &accepted, &first_closed });
    defer task.cancel(io) catch {};

    var client: Client = .{ .allocator = testing.allocator, .io = io };
    defer client.deinit();

    var url_buf: [64]u8 = undefined;
    const url = try std.mem.print(&url_buf, "http://127.0.0.1:{d}/", .{port});
    {
        var req = try client.request(.GET, try Uri.parse(url), .{});
        defer req.deinit();
        try req.sendBodiless();
        var resp = try req.receiveHead();
        var transfer: [64]u8 = undefined;
        const body = try resp.reader(&transfer).allocRemaining(testing.allocator, .limited(64));
        defer testing.allocator.free(body);
        try testing.expectEqualStrings("one", body);
    }

    try first_closed.wait(io);
    // Wait until the loopback FIN arrives in the client socket buffer.
    const pooled: *Connection = @alignCast(@fieldParentPtr("pool_node", client.pool.inner.free.last.?));
    const deadline = Io.Clock.awake.now(io).addDuration(.fromSeconds(2));
    while (Io.Clock.awake.now(io).compare(.lt, deadline)) {
        if (try probeConnection(pooled) != .alive) break;
        try Io.sleep(io, .fromMilliseconds(1), .awake);
    }

    {
        var req = try client.request(.GET, try Uri.parse(url), .{});
        defer req.deinit();
        try req.sendBodiless();
        var resp = try req.receiveHead();
        var transfer: [64]u8 = undefined;
        const body = try resp.reader(&transfer).allocRemaining(testing.allocator, .limited(64));
        defer testing.allocator.free(body);
        try testing.expectEqualStrings("two", body);
    }
    try task.await(io);
    try testing.expectEqual(@as(u32, 2), accepted);
}

fn expectTlsCloseNotifyEviction(io: Io, delayed: bool) !void {
    var listener = try listenLoopback(io);
    defer listener.deinit(io);
    const port = listener.socket.address.getPort();

    const Server = struct {
        fn run(
            l: *Io.net.Server,
            io_arg: Io,
            wait_before_close: bool,
            accepted: *u32,
            send_close: *Io.Event,
            notified: *Io.Event,
            done: *Io.Event,
        ) !void {
            var conn1: TestTlsConn = undefined;
            try conn1.accept(l, io_arg);
            defer conn1.deinit();
            accepted.* += 1;
            var req_buf: [512]u8 = undefined;
            _ = try conn1.readUntil(&req_buf, "\r\n\r\n");
            try conn1.writeAll("HTTP/1.1 200 OK\r\nContent-Length: 3\r\n\r\none");
            if (wait_before_close) try send_close.wait(io_arg);
            try conn1.closeNotify();
            notified.set(io_arg);

            var conn2: TestTlsConn = undefined;
            try conn2.accept(l, io_arg);
            defer conn2.deinit();
            accepted.* += 1;
            _ = try conn2.readUntil(&req_buf, "\r\n\r\n");
            try conn2.writeAll("HTTP/1.1 200 OK\r\nContent-Length: 3\r\n\r\ntwo");
            try conn2.closeNotify();
            try done.wait(io_arg);
        }
    };

    var accepted: u32 = 0;
    var send_close: Io.Event = .unset;
    var notified: Io.Event = .unset;
    var done: Io.Event = .unset;
    var task = try io.concurrent(Server.run, .{ &listener, io, delayed, &accepted, &send_close, &notified, &done });
    defer {
        send_close.set(io);
        done.set(io);
        task.cancel(io) catch {};
    }

    var trust: tls.TrustStore = undefined;
    try trust.initPem(tls.test_p521_root_pem);
    defer trust.deinit(testing.allocator);

    var client: Client = .{ .allocator = testing.allocator, .io = io, .custom_trust = &trust };
    defer client.deinit();

    var url_buf: [64]u8 = undefined;
    const url = try std.mem.print(&url_buf, "https://localhost:{d}/", .{port});
    {
        const body = try fetchBody(&client, url, null);
        defer testing.allocator.free(body);
        try testing.expectEqualStrings("one", body);
    }

    const pooled: *Connection = @alignCast(@fieldParentPtr("pool_node", client.pool.inner.free.last.?));
    if (delayed) {
        try testing.expectEqual(ProbeResult.alive, try probeConnection(pooled));
        send_close.set(io);
    }
    try notified.wait(io);
    const deadline = Io.Clock.awake.now(io).addDuration(.fromSeconds(2));
    var detected = false;
    while (Io.Clock.awake.now(io).compare(.lt, deadline)) {
        if (try probeConnection(pooled) != .alive) {
            detected = true;
            break;
        }
        try Io.sleep(io, .fromMilliseconds(1), .awake);
    }
    try testing.expect(detected);

    {
        const body = try fetchBody(&client, url, false);
        defer testing.allocator.free(body);
        try testing.expectEqualStrings("two", body);
    }
    done.set(io);
    try task.await(io);
    try testing.expectEqual(@as(u32, 2), accepted);
}

test "http.Client evicts pooled TLS connection after server sends close_notify" {
    try expectTlsCloseNotifyEviction(testing.io, false);
}

test "http.Client evicts pooled TLS connection after delayed close_notify in kernel socket" {
    try expectTlsCloseNotifyEviction(testing.io, true);
}

test "http.Client evicts pooled connections past max_idle_age" {
    const io = testing.io;
    const addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try addr.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    const port = listener.socket.address.getPort();

    const Server = struct {
        fn run(l: *Io.net.Server, io_arg: Io, accepted: *u32, done: *Io.Event) !void {
            var conn1 = try l.accept(io_arg);
            defer conn1.close(io_arg);
            accepted.* += 1;
            {
                var r_buf: [512]u8 = undefined;
                var sr = conn1.reader(io_arg, &r_buf);
                while ((try sr.interface.takeDelimiter('\n')).?.len > 1) {}
                var w_buf: [256]u8 = undefined;
                var sw = conn1.writer(io_arg, &w_buf);
                try sw.interface.writeAll("HTTP/1.1 200 OK\r\nContent-Length: 3\r\n\r\none");
                try sw.interface.flush();
            }
            {
                var conn2 = try l.accept(io_arg);
                defer conn2.close(io_arg);
                accepted.* += 1;
                var r_buf: [512]u8 = undefined;
                var sr = conn2.reader(io_arg, &r_buf);
                while ((try sr.interface.takeDelimiter('\n')).?.len > 1) {}
                var w_buf: [256]u8 = undefined;
                var sw = conn2.writer(io_arg, &w_buf);
                try sw.interface.writeAll("HTTP/1.1 200 OK\r\nContent-Length: 3\r\n\r\ntwo");
                try sw.interface.flush();
            }
            try done.wait(io_arg);
        }
    };

    var accepted: u32 = 0;
    var done: Io.Event = .unset;
    var task = try io.concurrent(Server.run, .{ &listener, io, &accepted, &done });
    defer {
        done.set(io);
        task.cancel(io) catch {};
    }

    var client: Client = .{
        .allocator = testing.allocator,
        .io = io,
        .max_idle_age = .fromMilliseconds(15),
    };
    defer client.deinit();

    var url_buf: [64]u8 = undefined;
    const url = try std.mem.print(&url_buf, "http://127.0.0.1:{d}/", .{port});
    {
        var req = try client.request(.GET, try Uri.parse(url), .{});
        defer req.deinit();
        try testing.expect(!req.reused);
        try req.sendBodiless();
        var resp = try req.receiveHead();
        var transfer: [64]u8 = undefined;
        const body = try resp.reader(&transfer).allocRemaining(testing.allocator, .limited(64));
        defer testing.allocator.free(body);
        try testing.expectEqualStrings("one", body);
    }

    try Io.sleep(io, .fromMilliseconds(25), .awake);

    {
        var req = try client.request(.GET, try Uri.parse(url), .{});
        defer req.deinit();
        try testing.expect(!req.reused);
        try req.sendBodiless();
        var resp = try req.receiveHead();
        var transfer: [64]u8 = undefined;
        const body = try resp.reader(&transfer).allocRemaining(testing.allocator, .limited(64));
        defer testing.allocator.free(body);
        try testing.expectEqualStrings("two", body);
    }
    done.set(io);
    try task.await(io);
    try testing.expectEqual(@as(u32, 2), accepted);
    try testing.expectEqual(@as(u32, 1), client.pool.inner.free_len);
}

test "http.Client cancels promptly during stalled TLS handshake" {
    const io = testing.io;
    const addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try addr.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    const port = listener.socket.address.getPort();

    const StallServer = struct {
        fn run(l: *Io.net.Server, io_arg: Io, accepted: *Io.Event, done: *Io.Event) void {
            var conn = l.accept(io_arg) catch return;
            defer conn.close(io_arg);
            accepted.set(io_arg);
            done.wait(io_arg) catch {}; // ziglint-ignore: Z026
        }
    };
    var accepted: Io.Event = .unset;
    var done: Io.Event = .unset;
    var server_task = try io.concurrent(StallServer.run, .{ &listener, io, &accepted, &done });
    defer {
        done.set(io);
        server_task.cancel(io);
    }

    var client: Client = .{ .allocator = testing.allocator, .io = io };
    defer client.deinit();

    var url_buf: [64]u8 = undefined;
    const url = try std.mem.print(&url_buf, "https://127.0.0.1:{d}/", .{port});
    const uri: Uri = try .parse(url);

    const Runner = struct {
        fn go(c: *Client, u: Uri) Client.RequestError!void {
            var req = try c.request(.GET, u, .{});
            req.deinit();
        }
    };
    var req_task = try io.concurrent(Runner.go, .{ &client, uri });
    try accepted.waitTimeout(io, .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } });

    const started = Io.Clock.awake.now(io);
    const result = req_task.cancel(io);
    const elapsed_ms = @divTrunc(started.untilNow(io, .awake).nanoseconds, std.time.ns_per_ms);
    try testing.expectError(error.Canceled, result);
    try testing.expect(elapsed_ms < 1000);
}

test "http.Client with resolveWithIo connects to a host name that the Io resolves" {
    const mar = @import("marionette");
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var listener = try mar.AnyNetworkControl.hostIp4(0, 8080).listen(io, .{});
        defer listener.deinit(io);
        var task = try io.concurrent(servePong, .{ &listener, io });
        defer task.cancel(io) catch {};

        var client: Client = .{
            .allocator = testing.allocator,
            .io = io,
            .tune_socket = null,
            .resolve = resolveWithIo,
        };
        defer client.deinit();
        const body = try fetchBody(&client, "http://node0:8080/ping", null);
        defer testing.allocator.free(body);
        try testing.expectEqualStrings("pong", body);
        try task.await(io);
    }
}

fn servePong(listener: *Io.net.Server, io: Io) !void {
    var conn = try listener.accept(io);
    defer conn.close(io);
    var read_buffer: [4096]u8 = undefined;
    var write_buffer: [4096]u8 = undefined;
    var reader = conn.reader(io, &read_buffer);
    var writer = conn.writer(io, &write_buffer);
    var server: std.http.Server = .init(&reader.interface, &writer.interface);
    var request = try server.receiveHead();
    try request.respond("pong", .{ .status = .ok, .keep_alive = false });
}

const TestProxy = struct {
    listener: Io.net.Server,
    target: u16,
    reply: []const u8 = "HTTP/1.1 200 Connection established\r\n\r\n",
    request: [512]u8 = undefined,
    request_len: usize = 0,

    fn choice(self: *const TestProxy) Proxies.Choice {
        return .{ .proxy = .{
            .host = .{ .bytes = "proxy.test" },
            .port = self.listener.socket.address.getPort(),
            .authorization = "Basic dTpw",
        } };
    }

    /// Accepts one connection and forwards it to `target`.
    fn serve(self: *TestProxy, io: Io) !void {
        var conn: TestPlainConn = undefined;
        try conn.accept(&self.listener, io);
        defer conn.deinit();
        self.request_len = (try conn.readUntil(&self.request, "\r\n\r\n")).len;
        try conn.writeAll(self.reply);
        if (!std.mem.startsWith(u8, self.reply, "HTTP/1.1 200")) return;

        const address: Io.net.IpAddress = .{ .ip4 = .loopback(self.target) };
        const upstream = try address.connect(io, .{ .mode = .stream });
        defer upstream.close(io);
        var back = try io.concurrent(forward, .{ io, upstream, conn.stream });
        defer back.cancel(io) catch {};
        try forward(io, conn.stream, upstream);
    }

    fn forward(io: Io, from: Io.net.Stream, to: Io.net.Stream) !void {
        var read_buffer: [4096]u8 = undefined;
        var reader = from.reader(io, &read_buffer);
        var writer = to.writer(io, &.{});
        while (true) {
            reader.interface.fillMore() catch |err| switch (err) {
                error.EndOfStream => return,
                error.ReadFailed => |e| return e,
            };
            try writer.interface.writeAll(reader.interface.buffered());
            reader.interface.tossBuffered();
        }
    }
};

fn resolveToLoopback(
    _: Io,
    _: HostName,
    port: u16,
    out: *[max_resolved]Io.net.IpAddress,
) HostName.LookupError![]Io.net.IpAddress {
    out[0] = .{ .ip4 = .loopback(port) };
    return out[0..1];
}

test "http.Client sends requests through a proxy tunnel" {
    const io = testing.io;
    var server = try listenLoopback(io);
    defer server.deinit(io);
    var server_task = try io.concurrent(servePong, .{ &server, io });
    defer server_task.cancel(io) catch {};
    var relay: TestProxy = .{ .listener = try listenLoopback(io), .target = server.socket.address.getPort() };
    defer relay.listener.deinit(io);
    var relay_task = try io.concurrent(TestProxy.serve, .{ &relay, io });
    defer relay_task.cancel(io) catch {};

    var client: Client = .{
        .allocator = testing.allocator,
        .io = io,
        .resolve = resolveToLoopback,
        .proxies = .{ .plain = relay.choice() },
    };
    defer client.deinit();
    const body = try fetchBody(&client, "http://example.com:8080/ping", null);
    defer testing.allocator.free(body);
    try testing.expectEqualStrings("pong", body);
    try server_task.await(io);
    try testing.expectEqualStrings(
        "CONNECT example.com:8080 HTTP/1.1\r\nhost: example.com:8080\r\n" ++
            "user-agent: jig\r\nproxy-authorization: Basic dTpw\r\n\r\n",
        relay.request[0..relay.request_len],
    );
}

test "http.Client checks the certificate of the host behind a proxy" {
    const io = testing.io;
    var trust: tls.TrustStore = undefined;
    try trust.initPem(tls.test_p521_root_pem);
    defer trust.deinit(testing.allocator);
    var server = try listenLoopback(io);
    defer server.deinit(io);
    var conn: TestTlsConn = undefined;
    var server_task = try io.concurrent(TestTlsConn.accept, .{ &conn, &server, io });
    defer if (server_task.cancel(io)) conn.deinit() else |_| {};
    var relay: TestProxy = .{ .listener = try listenLoopback(io), .target = server.socket.address.getPort() };
    defer relay.listener.deinit(io);
    var relay_task = try io.concurrent(TestProxy.serve, .{ &relay, io });
    defer relay_task.cancel(io) catch {};

    var client: Client = .{
        .allocator = testing.allocator,
        .io = io,
        .custom_trust = &trust,
        .resolve = resolveToLoopback,
        .proxies = .{ .tls = relay.choice() },
    };
    defer client.deinit();
    const uri: Uri = try .parse("https://example.com/");
    try testing.expectError(error.CertificateHostnameMismatch, client.request(.GET, uri, .{}));
}

test "http.Client reports why a proxy did not open a tunnel" {
    const io = testing.io;
    const cases = [_]struct { []const u8, anyerror }{
        .{ "HTTP/1.1 407 Proxy Authentication Required\r\n\r\n", error.ProxyAuthenticationRequired },
        .{ "HTTP/1.1 403 Forbidden\r\n\r\n", error.ProxyRefused },
        .{ "HTTP/1.1 503 Service Unavailable\r\n\r\n", error.ProxyUnavailable },
        .{ "SSH-2.0-OpenSSH\r\n\r\n", error.ProxyResponseInvalid },
        .{ "", error.EndOfStream },
    };
    for (cases) |case| {
        const reply, const expected = case;
        var relay: TestProxy = .{ .listener = try listenLoopback(io), .target = 0, .reply = reply };
        defer relay.listener.deinit(io);
        var relay_task = try io.concurrent(TestProxy.serve, .{ &relay, io });
        defer relay_task.cancel(io) catch {};
        var client: Client = .{
            .allocator = testing.allocator,
            .io = io,
            .resolve = resolveToLoopback,
            .proxies = .{ .plain = relay.choice() },
        };
        defer client.deinit();
        try testing.expectError(expected, client.request(.GET, try Uri.parse("http://example.com/"), .{}));
    }
}

test "http.Client resolves localhost and cancels promptly during stalled DNS lookup" {
    const io = testing.io;
    var addrs: [max_resolved]Io.net.IpAddress = undefined;
    const resolved = try resolveHost(io, try HostName.init("localhost"), 443, &addrs);
    try testing.expect(resolved.len > 0);
    for (resolved) |addr| try testing.expectEqual(@as(u16, 443), addr.getPort());

    // Simulate a getaddrinfo thread that never finishes (write end held open).
    const fds = try Io.Threaded.pipe2(.{ .CLOEXEC = true });
    const read_file: Io.File = .{ .handle = fds[0], .flags = .{ .nonblocking = false } };
    const write_file: Io.File = .{ .handle = fds[1], .flags = .{ .nonblocking = false } };
    defer read_file.close(io);
    defer write_file.close(io);

    const job: LookupJob = .{ .write_fd = fds[1], .host_z = @splat(0), .port = 443 };
    var out: [max_resolved]Io.net.IpAddress = undefined;
    const Waiter = struct {
        fn go(
            io_arg: Io,
            rf: Io.File,
            j: *const LookupJob,
            buf: *[max_resolved]Io.net.IpAddress,
        ) HostName.LookupError![]Io.net.IpAddress {
            return awaitLookup(io_arg, rf, j, buf);
        }
    };
    var task = try io.concurrent(Waiter.go, .{ io, read_file, &job, &out });
    try Io.sleep(io, .fromMilliseconds(20), .awake);
    const started = Io.Clock.awake.now(io);
    const result = task.cancel(io);
    const elapsed_ms = @divTrunc(started.untilNow(io, .awake).nanoseconds, std.time.ns_per_ms);
    try testing.expectError(error.Canceled, result);
    try testing.expect(elapsed_ms < 1000);
}

test "sameOrigin matches wss with https and ws with http without downgrade" {
    const https: Uri = try .parse("https://api.example.com/v1");
    const wss: Uri = try .parse("wss://api.example.com/v1/responses");
    const wss_443: Uri = try .parse("wss://api.example.com:443/v1/responses");
    const wss_8443: Uri = try .parse("wss://api.example.com:8443/v1/responses");
    const http_uri: Uri = try .parse("http://api.example.com/v1");
    const ws: Uri = try .parse("ws://api.example.com/v1/responses");
    const ws_80: Uri = try .parse("ws://api.example.com:80/v1/responses");

    try testing.expect(sameOrigin(https, wss));
    try testing.expect(sameOrigin(https, wss_443));
    try testing.expect(!sameOrigin(https, wss_8443));
    try testing.expect(!sameOrigin(https, ws));
    try testing.expect(!sameOrigin(https, http_uri));
    try testing.expect(sameOrigin(http_uri, ws));
    try testing.expect(sameOrigin(http_uri, ws_80));
    try testing.expect(!sameOrigin(http_uri, wss));
}
