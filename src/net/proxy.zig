//! HTTP proxies from the environment, and `CONNECT` tunnels through them.

const std = @import("std");
const Io = std.Io;
const HostName = Io.net.HostName;
const Allocator = std.mem.Allocator;
const Uri = std.Uri;

const http = @import("http.zig");

const response_head_max: usize = 8 * 1024;
const informational_responses_max: u8 = 8;

pub const Proxy = struct {
    host: HostName,
    port: u16,
    /// The value of the `Proxy-Authorization` header.
    authorization: ?[]const u8 = null,

    pub const TunnelError = Io.Cancelable || Io.Reader.Error || Io.Writer.Error ||
        Io.net.Stream.Reader.Error || Io.net.Stream.Writer.Error || error{
        /// The proxy requires other credentials.
        ProxyAuthenticationRequired,
        /// The proxy cannot reach the host at the moment.
        ProxyUnavailable,
        /// The proxy does not allow connections to the host.
        ProxyRefused,
        ProxyResponseInvalid,
    };

    /// Asks the proxy at the other end of `stream` to connect to `host` and
    /// `port`. Then `stream` carries the bytes of that connection.
    pub fn openTunnel(self: Proxy, io: Io, stream: Io.net.Stream, host: HostName, port: u16) TunnelError!void {
        var write_buffer: [1024]u8 = undefined;
        var writer = stream.writer(io, &write_buffer);
        self.writeConnect(&writer.interface, host, port) catch |err| return writer.err orelse err;

        var read_buffer: [response_head_max]u8 = undefined;
        var reader = stream.reader(io, &read_buffer);
        const status = receiveStatus(&reader.interface) catch |err| switch (err) {
            error.ReadFailed => return reader.err orelse err,
            else => |e| return e,
        };
        if (status.class() != .success) {
            if (status == .proxy_auth_required) return error.ProxyAuthenticationRequired;
            return if (http.isRetryable(@backingInt(status))) error.ProxyUnavailable else error.ProxyRefused;
        }
        if (reader.interface.bufferedLen() > 0) return error.ProxyResponseInvalid;
    }

    fn writeConnect(self: Proxy, w: *Io.Writer, host: HostName, port: u16) Io.Writer.Error!void {
        const ipv6 = std.mem.findScalar(u8, host.bytes, ':') != null;
        const open = if (ipv6) "[" else "";
        const close = if (ipv6) "]" else "";
        try w.print("CONNECT {s}{s}{s}:{d} HTTP/1.1\r\n", .{ open, host.bytes, close, port });
        try w.print("host: {s}{s}{s}:{d}\r\nuser-agent: jig\r\n", .{ open, host.bytes, close, port });
        if (self.authorization) |value| try w.print("proxy-authorization: {s}\r\n", .{value});
        try w.writeAll("\r\n");
        try w.flush();
    }

    fn receiveStatus(in: *Io.Reader) error{ ReadFailed, EndOfStream, ProxyResponseInvalid }!http.Status {
        var reader: std.http.Reader = .{
            .in = in,
            .interface = undefined,
            .state = .ready,
            .max_head_len = response_head_max,
            .side = .response,
        };
        for (0..informational_responses_max) |_| {
            const bytes = reader.receiveHead() catch |err| switch (err) {
                error.ReadFailed => return error.ReadFailed,
                error.HttpConnectionClosing, error.HttpRequestTruncated => return error.EndOfStream,
                else => return error.ProxyResponseInvalid,
            };
            const head = http.ResponseHead.parse(bytes) catch return error.ProxyResponseInvalid;
            if (head.status.class() != .informational) return head.status;
            reader.state = .ready;
        }
        return error.ProxyResponseInvalid;
    }
};

/// The proxies of the user's environment.
pub const Proxies = struct {
    plain: Choice = .direct,
    tls: Choice = .direct,
    /// Hosts that connect directly, separated by commas or spaces.
    bypass: []const u8 = "",

    pub const Choice = union(enum) {
        direct,
        proxy: Proxy,
        /// The variable holds an invalid URL or a type of proxy that is not supported.
        unsupported,
    };

    /// Reads `HTTP_PROXY`, `HTTPS_PROXY`, `ALL_PROXY`, and `NO_PROXY`. The
    /// lowercase name of a variable takes precedence. The result can refer to
    /// memory in `arena` and `env`.
    pub fn fromEnviron(arena: Allocator, env: *const std.process.Environ.Map) Allocator.Error!Proxies {
        return .{
            .plain = try choose(arena, env, &.{ "http_proxy", "HTTP_PROXY", "all_proxy", "ALL_PROXY" }),
            .tls = try choose(arena, env, &.{ "https_proxy", "HTTPS_PROXY", "all_proxy", "ALL_PROXY" }),
            .bypass = firstSet(env, &.{ "no_proxy", "NO_PROXY" }) orelse "",
        };
    }

    /// Returns the proxy for connections to `host` and `port`, or null for a
    /// direct connection. Loopback hosts never use a proxy.
    pub fn select(
        self: *const Proxies,
        protocol: http.Protocol,
        host: HostName,
        port: u16,
    ) error{UnsupportedProxy}!?Proxy {
        const choice = switch (protocol) {
            .plain => self.plain,
            .tls => self.tls,
        };
        if (choice == .direct or isLoopback(host.bytes) or self.bypasses(host.bytes, port)) return null;
        return switch (choice) {
            .direct => null,
            .proxy => |proxy| proxy,
            .unsupported => error.UnsupportedProxy,
        };
    }

    fn bypasses(self: *const Proxies, host: []const u8, port: u16) bool {
        var entries = std.mem.tokenizeAny(u8, self.bypass, ", \t");
        while (entries.next()) |entry| {
            if (std.mem.eql(u8, entry, "*")) return true;
            const pattern, const pattern_port = splitPort(entry);
            if (pattern_port) |only| if (only != port) continue;
            if (matches(pattern, host)) return true;
        }
        return false;
    }
};

fn firstSet(env: *const std.process.Environ.Map, names: []const []const u8) ?[]const u8 {
    for (names) |name| {
        const value = env.get(name) orelse continue;
        if (value.len > 0) return value;
    }
    return null;
}

fn choose(
    arena: Allocator,
    env: *const std.process.Environ.Map,
    names: []const []const u8,
) Allocator.Error!Proxies.Choice {
    const text = firstSet(env, names) orelse return .direct;
    const url = if (std.mem.find(u8, text, "://") == null) try arena.print("http://{s}", .{text}) else text;
    const uri = Uri.parse(url) catch return .unsupported;
    if (!std.ascii.eqlIgnoreCase(uri.scheme, "http")) return .unsupported;
    var host_buffer: [HostName.max_len]u8 = undefined;
    const host = http.hostOf(uri, &host_buffer) catch return .unsupported;
    return .{ .proxy = .{
        .host = .{ .bytes = try arena.dupe(u8, host.bytes) },
        .port = uri.port orelse 80,
        .authorization = try authorizationOf(arena, uri),
    } };
}

fn authorizationOf(arena: Allocator, uri: Uri) Allocator.Error!?[]const u8 {
    if (uri.user == null and uri.password == null) return null;
    const user: Uri.Component = uri.user orelse .empty;
    const password: Uri.Component = uri.password orelse .empty;
    const credentials = try arena.print("{s}:{s}", .{
        try user.toRawMaybeAlloc(arena), try password.toRawMaybeAlloc(arena),
    });
    return try arena.print("Basic {b64}", .{credentials});
}

fn isLoopback(host: []const u8) bool {
    if (Io.net.IpAddress.parse(host, 0)) |address| return switch (address) {
        .ip4 => |ip4| ip4.bytes[0] == 127,
        .ip6 => |ip6| std.mem.eql(u8, &ip6.bytes, &Io.net.Ip6Address.loopback(0).bytes),
    } else |_| {}
    return matches("localhost", host);
}

/// Reports whether `host` is `pattern` or a subdomain of it. A pattern can
/// start with `.` or `*.`.
fn matches(pattern: []const u8, host: []const u8) bool {
    const wildcard = std.mem.cutPrefix(u8, pattern, "*") orelse pattern;
    const domain = std.mem.cutPrefix(u8, wildcard, ".") orelse wildcard;
    if (domain.len == 0 or !std.ascii.endsWithIgnoreCase(host, domain)) return false;
    return host.len == domain.len or host[host.len - domain.len - 1] == '.';
}

fn splitPort(entry: []const u8) struct { []const u8, ?u16 } {
    if (std.mem.cutPrefix(u8, entry, "[")) |rest| {
        const address, const after = std.mem.cutScalar(u8, rest, ']') orelse return .{ entry, null };
        const port = std.mem.cutPrefix(u8, after, ":") orelse return .{ address, null };
        return .{ address, std.fmt.parseInt(u16, port, 10) catch null };
    }
    const host, const port = std.mem.cutScalar(u8, entry, ':') orelse return .{ entry, null };
    return .{ host, std.fmt.parseInt(u16, port, 10) catch return .{ entry, null } };
}

const testing = std.testing;

fn testEnviron(entries: []const [2][]const u8) !std.process.Environ.Map {
    var env: std.process.Environ.Map = .init(testing.allocator);
    errdefer env.deinit();
    for (entries) |entry| try env.put(entry[0], entry[1]);
    return env;
}

test "proxies are read from the environment" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var env = try testEnviron(&.{
        .{ "HTTPS_PROXY", "http://ignored:1" },
        .{ "https_proxy", "http://us%40er:p%3Ass@proxy.test:3128/" },
        .{ "http_proxy", "" },
        .{ "ALL_PROXY", "fallback.test:8080" },
    });
    defer env.deinit();
    const proxies: Proxies = try .fromEnviron(arena, &env);
    const target: HostName = .{ .bytes = "example.com" };

    const secure = try proxies.select(.tls, target, 443) orelse return error.TestExpectedProxy;
    try testing.expectEqualStrings("proxy.test", secure.host.bytes);
    try testing.expectEqual(3128, secure.port);
    try testing.expectEqualStrings("Basic dXNAZXI6cDpzcw==", secure.authorization orelse "");

    const plain = try proxies.select(.plain, target, 80) orelse return error.TestExpectedProxy;
    try testing.expectEqualStrings("fallback.test", plain.host.bytes);
    try testing.expectEqual(8080, plain.port);
    try testing.expectEqual(null, plain.authorization);
}

test "a proxy that is not supported is an error instead of a direct connection" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    for ([_][]const u8{ "socks5://proxy.test:1080", "https://proxy.test", "http://", "http://proxy.test:port" }) |url| {
        var env = try testEnviron(&.{.{ "ALL_PROXY", url }});
        defer env.deinit();
        const proxies: Proxies = try .fromEnviron(arena_state.allocator(), &env);
        const target: HostName = .{ .bytes = "example.com" };
        try testing.expectError(error.UnsupportedProxy, proxies.select(.tls, target, 443));
        try testing.expectEqual(null, try proxies.select(.tls, .{ .bytes = "localhost" }, 443));
    }
}

test "NO_PROXY and loopback hosts connect directly" {
    const Case = struct { bypass: []const u8, host: []const u8, port: u16 = 443, direct: bool };
    const cases = [_]Case{
        .{ .bypass = "", .host = "example.com", .direct = false },
        .{ .bypass = "", .host = "localhost", .direct = true },
        .{ .bypass = "", .host = "app.localhost", .direct = true },
        .{ .bypass = "", .host = "127.8.0.1", .direct = true },
        .{ .bypass = "", .host = "::1", .direct = true },
        .{ .bypass = "*", .host = "example.com", .direct = true },
        .{ .bypass = "other.test, example.com", .host = "EXAMPLE.com", .direct = true },
        .{ .bypass = "example.com", .host = "api.example.com", .direct = true },
        .{ .bypass = "example.com", .host = "notexample.com", .direct = false },
        .{ .bypass = ".example.com", .host = "api.example.com", .direct = true },
        .{ .bypass = "*.example.com", .host = "api.example.com", .direct = true },
        .{ .bypass = "example.com:8443", .host = "example.com", .direct = false },
        .{ .bypass = "example.com:8443", .host = "example.com", .port = 8443, .direct = true },
        .{ .bypass = "10.0.0.7", .host = "10.0.0.7", .direct = true },
        .{ .bypass = "fd00::7", .host = "fd00::7", .direct = true },
        .{ .bypass = "[fd00::7]:443", .host = "fd00::7", .direct = true },
        .{ .bypass = ",. *.", .host = "example.com", .direct = false },
    };
    for (cases) |case| {
        errdefer std.debug.print("bypass={s} host={s}\n", .{ case.bypass, case.host });
        const proxies: Proxies = .{
            .tls = .{ .proxy = .{ .host = .{ .bytes = "proxy.test" }, .port = 3128 } },
            .bypass = case.bypass,
        };
        const selected = try proxies.select(.tls, .{ .bytes = case.host }, case.port);
        try testing.expectEqual(case.direct, selected == null);
    }
}
