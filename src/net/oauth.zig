//! OAuth 2.1 authorization code flow with PKCE S256, RFC 9728/8414 metadata
//! discovery, RFC 7591 Dynamic Client Registration, and token refresh.

const std = @import("std");
const base64url = std.base64.url_safe_no_pad;
const Sha256 = std.crypto.hash.sha2.Sha256;
const Io = std.Io;
const Allocator = std.mem.Allocator;

const Locked = @import("../base/locked.zig").Locked;
const owned = @import("../base/owned.zig");
const helpers = @import("../testing.zig");
const http_client = @import("http.zig");

const max_metadata_bytes = 256 * 1024;
const max_token_bytes = 256 * 1024;
const callback_read_timeout: Io.Duration = .fromSeconds(5);
const max_concurrent_callbacks: u32 = 16;
const callback_complete_page = @embedFile("oauth_complete.html");
const callback_failed_page = @embedFile("oauth_failed.html");

pub const Diagnostics = http_client.Diagnostics;

fn fail(diagnostics: *Diagnostics, comptime fmt: []const u8, args: anytype) error{OAuth} {
    return diagnostics.failWith(error.OAuth, fmt, args);
}

pub const Grant = struct {
    access: []const u8,
    refresh: ?[]const u8 = null,
    /// Expiry timestamp in milliseconds since the Unix epoch.
    expires: ?i64 = null,
    issuer: ?[]const u8 = null,
    resource: ?[]const u8 = null,
    token_endpoint: ?[]const u8 = null,
    client_id: ?[]const u8 = null,
    client_secret: ?[]const u8 = null,
    token_auth_method: ?[]const u8 = null,
    scope: ?[]const u8 = null,
};

pub const Error = error{
    OutOfMemory,
    OAuth,
    Transient,
    Timeout,
    Canceled,
};

pub const Challenge = struct {
    resource_metadata: ?[]const u8 = null,
    scope: ?[]const u8 = null,
    err: ?[]const u8 = null,
    error_description: ?[]const u8 = null,
};

pub const ClientConfig = struct {
    client_id: ?[]const u8 = null,
    client_secret: ?[]const u8 = null,
    scopes: []const []const u8 = &.{},
};

pub const ResourceMetadata = struct {
    resource: []const u8,
    authorization_server: []const u8,
    scopes: ?[]const u8 = null,
};

pub const ServerMetadata = struct {
    issuer: []const u8,
    authorization_endpoint: []const u8,
    token_endpoint: []const u8,
    registration_endpoint: ?[]const u8 = null,
    iss_parameter_supported: bool = false,
    supports_none_auth: bool = true,
    supports_post_auth: bool = false,
    supports_basic_auth: bool = false,
};

/// Active OAuth 2.1 login waiting on a localhost loopback callback.
pub const Flow = struct {
    gpa: Allocator,
    io: Io,
    client: *http_client.Client,
    arena_state: std.heap.ArenaAllocator,
    server: Io.net.Server,
    authorization_url: []const u8,
    redirect_uri: []const u8,
    state: [43]u8,
    code_verifier: [43]u8,
    resource: []const u8,
    server_meta: ServerMetadata,
    client_id: []const u8,
    client_secret: ?[]const u8,
    token_auth_method: []const u8,
    scope: ?[]const u8,

    pub fn deinit(self: *Flow) void {
        self.server.deinit(self.io);
        self.arena_state.deinit();
        self.* = undefined;
    }

    /// Completes the login once the browser redirects to `redirect_uri`,
    /// returning stored OAuth credentials in `out_arena`.
    pub fn waitAndExchange(
        self: *Flow,
        out_arena: Allocator,
        now_ms: i64,
        timeout: Io.Duration,
        diagnostics: *Diagnostics,
    ) Error!Grant {
        const scratch = self.arena_state.allocator();
        const callback = try self.waitForCallback(scratch, timeout, diagnostics);
        if (callback.err) |code| {
            if (callback.error_description) |desc| {
                return fail(
                    diagnostics,
                    "authorization failed ({s}): {s}",
                    .{ code, desc },
                );
            }

            return fail(
                diagnostics,
                "authorization failed: {s}",
                .{code},
            );
        }
        if (callback.iss) |iss| {
            if (!sameIssuer(iss, self.server_meta.issuer)) {
                return fail(
                    diagnostics,
                    "callback issuer mismatch",
                    .{},
                );
            }
        } else if (self.server_meta.iss_parameter_supported) {
            return fail(
                diagnostics,
                "callback missing required iss parameter",
                .{},
            );
        }

        const code = callback.code orelse {
            return fail(
                diagnostics,
                "callback missing authorization code",
                .{},
            );
        };

        return exchangeCode(self, out_arena, code, now_ms, diagnostics);
    }

    const CallbackSlot = struct {
        io: Io,
        gpa: Allocator,
        expected_state: *const [43]u8,
        ready: Io.Event = .unset,
        active: std.atomic.Value(u32) = .init(0),
        params: Locked(?CallbackParams) = .init(null),
        arena_state: std.heap.ArenaAllocator,

        fn deliver(self: *CallbackSlot, params: CallbackParams) bool {
            const guard = self.params.lock(self.io);
            defer guard.unlock(self.io);
            if (guard.value.* != null) return false;
            guard.value.* = owned.dupe(self.arena_state.allocator(), params) catch return false;
            self.ready.set(self.io);
            return true;
        }
    };

    fn acceptLoop(self: *Flow, slot: *CallbackSlot, group: *Io.Group) void {
        while (!slot.ready.isSet()) {
            const stream = self.server.accept(self.io) catch return;
            if (slot.active.fetchAdd(1, .acq_rel) >= max_concurrent_callbacks) {
                _ = slot.active.fetchSub(1, .acq_rel);
                stream.close(self.io);
                continue;
            }
            group.concurrent(self.io, handleCallbackTask, .{ self.gpa, self.io, stream, slot }) catch {
                _ = slot.active.fetchSub(1, .acq_rel);
                stream.close(self.io);
            };
        }
    }

    fn waitForCallback(
        self: *Flow,
        arena: Allocator,
        timeout: Io.Duration,
        diagnostics: *Diagnostics,
    ) Error!CallbackParams {
        var slot: CallbackSlot = .{
            .io = self.io,
            .gpa = self.gpa,
            .expected_state = &self.state,
            .arena_state = .init(self.gpa),
        };
        defer slot.arena_state.deinit();

        var group: Io.Group = .init;
        defer group.cancel(self.io);
        var acceptor = self.io.concurrent(acceptLoop, .{ self, &slot, &group }) catch
            return fail(diagnostics, "cannot start callback listener", .{});
        defer acceptor.cancel(self.io);

        slot.ready.waitTimeout(
            self.io,
            .{ .duration = .{ .raw = timeout, .clock = .awake } },
        ) catch |err| switch (err) {
            error.Timeout => return error.Timeout,
            error.Canceled => return error.Canceled,
        };
        const found = slot.params.load(self.io) orelse return error.Timeout;
        return owned.dupe(arena, found);
    }
};

const CallbackParams = struct {
    code: ?[]const u8 = null,
    state: ?[]const u8 = null,
    iss: ?[]const u8 = null,
    err: ?[]const u8 = null,
    error_description: ?[]const u8 = null,
};

/// Sends an unauthenticated GET to `mcp_url` to extract any `WWW-Authenticate`
/// Bearer challenge.
pub fn probeChallenge(
    arena: Allocator,
    client: *http_client.Client,
    mcp_url: []const u8,
) Allocator.Error!?Challenge {
    const uri = std.Uri.parse(mcp_url) catch return null;
    if (!isAllowedEndpoint(uri)) return null;
    var req = client.request(.GET, uri, .{}) catch return null;
    defer req.deinit();
    req.sendBodiless() catch return null;
    var response = req.receiveHead() catch return null;
    var it = response.head.iterateHeaders();
    while (it.next()) |header| {
        if (!std.ascii.eqlIgnoreCase(header.name, "www-authenticate")) continue;
        if (try parseChallenge(arena, header.value)) |ch| return ch;
    }
    return null;
}

/// Prepares an interactive OAuth 2.1 login for `mcp_url`. Call
/// `Flow.waitAndExchange` after showing `Flow.authorization_url` to the user.
pub fn startLogin(
    gpa: Allocator,
    io: Io,
    client: *http_client.Client,
    mcp_url: []const u8,
    challenge: ?Challenge,
    client_cfg: ClientConfig,
    diagnostics: *Diagnostics,
) Error!Flow {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena_state.deinit();
    const arena = arena_state.allocator();

    const resource_meta = try discoverResource(arena, client, mcp_url, challenge, diagnostics);
    const server_meta = try discoverServer(arena, client, resource_meta.authorization_server, diagnostics);

    const address: Io.net.IpAddress = Io.net.IpAddress.parse("127.0.0.1", 0) catch unreachable;
    var server = address.listen(io, .{}) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => return fail(diagnostics, "cannot bind localhost callback: {t}", .{err}),
    };
    errdefer server.deinit(io);
    const port = server.socket.address.getPort();
    const redirect_uri = try arena.print("http://127.0.0.1:{d}/callback", .{port});

    const reg = try resolveClient(arena, client, server_meta, redirect_uri, client_cfg, diagnostics);
    const scope = try selectScope(arena, client_cfg, challenge, resource_meta);

    var state_buf: [43]u8 = undefined;
    var verifier_buf: [43]u8 = undefined;
    try randomToken(io, &state_buf, diagnostics);
    try randomToken(io, &verifier_buf, diagnostics);
    var challenge_buf: [43]u8 = undefined;
    pkceChallenge(&verifier_buf, &challenge_buf);

    const auth_url = try buildAuthUrl(arena, .{
        .endpoint = server_meta.authorization_endpoint,
        .client_id = reg.client_id,
        .redirect_uri = redirect_uri,
        .code_challenge = &challenge_buf,
        .state = &state_buf,
        .resource = resource_meta.resource,
        .scope = scope,
    });

    return .{
        .gpa = gpa,
        .io = io,
        .client = client,
        .arena_state = arena_state,
        .server = server,
        .authorization_url = auth_url,
        .redirect_uri = redirect_uri,
        .state = state_buf,
        .code_verifier = verifier_buf,
        .resource = resource_meta.resource,
        .server_meta = server_meta,
        .client_id = reg.client_id,
        .client_secret = reg.client_secret,
        .token_auth_method = reg.token_auth_method,
        .scope = scope,
    };
}

/// Refreshes an OAuth token using its stored refresh token and metadata.
pub fn refresh(
    out_arena: Allocator,
    client: *http_client.Client,
    stored: Grant,
    now_ms: i64,
    diagnostics: *Diagnostics,
) Error!Grant {
    const refresh_token = stored.refresh orelse return fail(diagnostics, "no refresh token stored", .{});
    const token_endpoint = stored.token_endpoint orelse return fail(diagnostics, "no token endpoint stored", .{});
    const client_id = stored.client_id orelse return fail(diagnostics, "no client_id stored", .{});
    const uri = std.Uri.parse(token_endpoint) catch return fail(diagnostics, "invalid token endpoint", .{});
    if (!isAllowedEndpoint(uri)) return fail(diagnostics, "token endpoint must use HTTPS", .{});

    var form: std.ArrayList(u8) = .empty;
    try appendFormParam(out_arena, &form, "grant_type", "refresh_token", true);
    try appendFormParam(out_arena, &form, "refresh_token", refresh_token, false);
    if (stored.resource) |res| try appendFormParam(out_arena, &form, "resource", res, false);

    const auth_method = stored.token_auth_method orelse "none";
    const basic_header = try applyClientAuth(out_arena, &form, auth_method, client_id, stored.client_secret);

    const token = try postTokenRequest(out_arena, client, uri, form.items, basic_header, now_ms, diagnostics);
    return owned.dupe(out_arena, Grant{
        .access = token.access,
        .refresh = token.refresh orelse refresh_token,
        .expires = token.expires,
        .issuer = stored.issuer,
        .resource = stored.resource,
        .token_endpoint = token_endpoint,
        .client_id = client_id,
        .client_secret = stored.client_secret,
        .token_auth_method = auth_method,
        .scope = token.scope orelse stored.scope,
    });
}

/// Parses a `Bearer` challenge from a `WWW-Authenticate` header value.
pub fn parseChallenge(arena: Allocator, header_value: []const u8) Allocator.Error!?Challenge {
    var rest = header_value;
    while (rest.len > 0) {
        rest = std.mem.trimStart(u8, rest, " \t,");
        if (rest.len == 0) break;
        const space = std.mem.findAny(u8, rest, " \t");
        const scheme = if (space) |i| rest[0..i] else rest;
        const is_bearer = std.ascii.eqlIgnoreCase(scheme, "bearer");
        if (space == null) return if (is_bearer) Challenge{} else null;
        rest = std.mem.trimStart(u8, rest[space.?..], " \t");
        var parsed: Challenge = .{};
        while (rest.len > 0) {
            rest = std.mem.trimStart(u8, rest, " \t");
            if (rest.len == 0) break;
            if (rest[0] == ',') {
                rest = rest[1..];
                continue;
            }
            const sep = std.mem.findAny(u8, rest, "= \t,") orelse {
                rest = "";
                break;
            };
            if (rest[sep] != '=') {
                // Start of another auth scheme (e.g. `Basic realm=..., Bearer ...`).
                break;
            }
            const name = rest[0..sep];
            rest = rest[sep + 1 ..];
            const val = try parseAuthParamValue(arena, &rest);
            if (is_bearer) {
                if (std.ascii.eqlIgnoreCase(name, "resource_metadata")) {
                    parsed.resource_metadata = val;
                } else if (std.ascii.eqlIgnoreCase(name, "scope")) {
                    parsed.scope = val;
                } else if (std.ascii.eqlIgnoreCase(name, "error")) {
                    parsed.err = val;
                } else if (std.ascii.eqlIgnoreCase(name, "error_description")) {
                    parsed.error_description = val;
                }
            }
        }
        if (is_bearer) return parsed;
    }
    return null;
}

fn parseAuthParamValue(arena: Allocator, rest: *[]const u8) Allocator.Error![]const u8 {
    const s = rest.*;
    if (s.len == 0) return "";
    if (s[0] != '"') {
        const end = std.mem.findAny(u8, s, ", \t") orelse s.len;
        rest.* = s[end..];
        return arena.dupe(u8, s[0..end]);
    }
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 1;
    while (i < s.len) : (i += 1) {
        if (s[i] == '\\' and i + 1 < s.len) {
            i += 1;
            try out.append(arena, s[i]);
            continue;
        }
        if (s[i] == '"') {
            i += 1;
            break;
        }
        try out.append(arena, s[i]);
    }
    rest.* = s[i..];
    return out.items;
}

/// Normalizes an MCP endpoint URL into its canonical RFC 8707 resource URI
/// (lowercase scheme/host, default port omitted, query and fragment stripped).
pub fn canonicalResource(arena: Allocator, mcp_url: []const u8) error{ OutOfMemory, BadUrl }![]const u8 {
    const uri = std.Uri.parse(mcp_url) catch return error.BadUrl;
    if (!std.ascii.eqlIgnoreCase(uri.scheme, "http") and !std.ascii.eqlIgnoreCase(uri.scheme, "https")) {
        return error.BadUrl;
    }
    const host_comp = uri.host orelse return error.BadUrl;
    var host_buf: [256]u8 = undefined;
    const raw_host = host_comp.toRaw(&host_buf) catch return error.BadUrl;
    const host = unbracketHost(raw_host);
    if (host.len == 0) return error.BadUrl;

    var out: std.ArrayList(u8) = .empty;
    const scheme_lower = if (std.ascii.eqlIgnoreCase(uri.scheme, "https")) "https" else "http";
    try out.appendSlice(arena, scheme_lower);
    try out.appendSlice(arena, "://");
    const has_colon = std.mem.findScalar(u8, host, ':') != null;
    if (has_colon) try out.append(arena, '[');
    for (host) |b| try out.append(arena, std.ascii.toLower(b));
    if (has_colon) try out.append(arena, ']');
    if (uri.port) |p| {
        const default_port: u16 = if (scheme_lower.len == 5) 443 else 80;
        if (p != default_port) try out.print(arena, ":{d}", .{p});
    }
    const path = uri.path.percent_encoded;
    if (path.len > 0 and !std.mem.eql(u8, path, "/")) {
        try out.appendSlice(arena, std.mem.trimEnd(u8, path, "/"));
    }
    return out.items;
}

fn unbracketHost(host: []const u8) []const u8 {
    if (host.len >= 2 and host[0] == '[' and host[host.len - 1] == ']') {
        return host[1 .. host.len - 1];
    }
    return host;
}

/// Allows `https://` for any host, or `http://` strictly for loopback hosts.
pub fn isAllowedEndpoint(uri: std.Uri) bool {
    const host_comp = uri.host orelse return false;
    var host_buf: [256]u8 = undefined;
    const raw_host = host_comp.toRaw(&host_buf) catch return false;
    const host = unbracketHost(raw_host);
    if (host.len == 0) return false;
    if (std.ascii.eqlIgnoreCase(uri.scheme, "https")) return true;
    if (std.ascii.eqlIgnoreCase(uri.scheme, "http")) {
        return std.ascii.eqlIgnoreCase(host, "localhost") or
            std.mem.eql(u8, host, "127.0.0.1") or
            std.mem.eql(u8, host, "::1");
    }
    return false;
}

pub fn discoverResource(
    arena: Allocator,
    client: *http_client.Client,
    mcp_url: []const u8,
    challenge: ?Challenge,
    diagnostics: *Diagnostics,
) Error!ResourceMetadata {
    const canonical = canonicalResource(arena, mcp_url) catch return fail(diagnostics, "invalid MCP URL", .{});
    const mcp_uri = std.Uri.parse(canonical) catch return fail(diagnostics, "invalid MCP URL", .{});
    if (!isAllowedEndpoint(mcp_uri)) return fail(diagnostics, "OAuth requires HTTPS (or localhost)", .{});

    var candidates: [3][]const u8 = undefined;
    var count: usize = 0;
    if (challenge) |ch| if (ch.resource_metadata) |url| {
        if (std.Uri.parse(url)) |meta_uri| {
            if (http_client.sameOrigin(mcp_uri, meta_uri)) {
                candidates[count] = url;
                count += 1;
            }
        } else |_| {}
    };
    const path = mcp_uri.path.percent_encoded;
    const origin = try formatOrigin(arena, mcp_uri, diagnostics);
    if (path.len > 0 and !std.mem.eql(u8, path, "/")) {
        candidates[count] = try arena.print("{s}/.well-known/oauth-protected-resource{s}", .{ origin, path });
        count += 1;
    }
    candidates[count] = try arena.print("{s}/.well-known/oauth-protected-resource", .{origin});
    count += 1;

    for (candidates[0..count]) |url| {
        const uri = std.Uri.parse(url) catch continue;
        if (!isAllowedEndpoint(uri)) continue;
        const raw = try fetchJsonOptional(RawResourceMetadata, arena, client, uri, diagnostics) orelse continue;
        return parseResourceMetadata(arena, raw, canonical, diagnostics);
    }
    return fail(diagnostics, "protected resource metadata not found for {s}", .{canonical});
}

const RawResourceMetadata = struct {
    resource: ?[]const u8 = null,
    authorization_servers: []const []const u8 = &.{},
    scopes_supported: []const []const u8 = &.{},
};

fn isResourcePrefix(arena: Allocator, advertised: []const u8, canonical: []const u8) Allocator.Error!bool {
    const norm = canonicalResource(arena, advertised) catch return false;
    if (std.mem.eql(u8, norm, canonical)) return true;
    const adv_uri = std.Uri.parse(norm) catch return false;
    const can_uri = std.Uri.parse(canonical) catch return false;
    if (!http_client.sameOrigin(adv_uri, can_uri)) return false;
    if (norm.len >= canonical.len) return false;
    return std.mem.startsWith(u8, canonical, norm) and canonical[norm.len] == '/';
}

fn parseResourceMetadata(
    arena: Allocator,
    raw: RawResourceMetadata,
    canonical: []const u8,
    diagnostics: *Diagnostics,
) Error!ResourceMetadata {
    const resource = if (raw.resource) |res| blk: {
        if (res.len == 0) return fail(diagnostics, "protected resource metadata has invalid resource", .{});
        if (!try isResourcePrefix(arena, res, canonical)) {
            return fail(diagnostics, "protected resource metadata resource does not match server URL", .{});
        }
        break :blk res;
    } else canonical;
    if (raw.authorization_servers.len == 0) {
        return fail(diagnostics, "protected resource metadata has no authorization servers", .{});
    }
    const first = raw.authorization_servers[0];
    if (first.len == 0) return fail(diagnostics, "invalid authorization server URL in metadata", .{});
    const as_uri = std.Uri.parse(first) catch
        return fail(diagnostics, "invalid authorization server URL in metadata", .{});
    if (!isAllowedEndpoint(as_uri)) return fail(diagnostics, "authorization server must use HTTPS", .{});
    const scopes = if (raw.scopes_supported.len > 0) try joinNonEmpty(arena, raw.scopes_supported) else null;
    return .{ .resource = resource, .authorization_server = first, .scopes = scopes };
}

pub fn discoverServer(
    arena: Allocator,
    client: *http_client.Client,
    issuer_url: []const u8,
    diagnostics: *Diagnostics,
) Error!ServerMetadata {
    const issuer_uri = std.Uri.parse(issuer_url) catch return fail(diagnostics, "invalid issuer URL", .{});
    if (!isAllowedEndpoint(issuer_uri)) return fail(diagnostics, "issuer must use HTTPS", .{});

    const origin = try formatOrigin(arena, issuer_uri, diagnostics);
    const path = std.mem.trimEnd(u8, issuer_uri.path.percent_encoded, "/");
    var candidates: [3][]const u8 = undefined;
    var count: usize = 0;
    if (path.len == 0) {
        candidates[0] = try arena.print("{s}/.well-known/oauth-authorization-server", .{origin});
        candidates[1] = try arena.print("{s}/.well-known/openid-configuration", .{origin});
        count = 2;
    } else {
        candidates[0] = try arena.print("{s}/.well-known/oauth-authorization-server{s}", .{ origin, path });
        candidates[1] = try arena.print("{s}/.well-known/openid-configuration{s}", .{ origin, path });
        candidates[2] = try arena.print("{s}{s}/.well-known/openid-configuration", .{ origin, path });
        count = 3;
    }

    for (candidates[0..count]) |url| {
        const uri = std.Uri.parse(url) catch continue;
        const raw = try fetchJsonOptional(RawServerMetadata, arena, client, uri, diagnostics) orelse continue;
        return parseServerMetadata(raw, issuer_url, diagnostics);
    }
    return fail(diagnostics, "authorization server metadata not found for {s}", .{issuer_url});
}

const RawServerMetadata = struct {
    issuer: ?[]const u8 = null,
    authorization_endpoint: ?[]const u8 = null,
    token_endpoint: ?[]const u8 = null,
    registration_endpoint: ?[]const u8 = null,
    code_challenge_methods_supported: []const []const u8 = &.{},
    authorization_response_iss_parameter_supported: bool = false,
    token_endpoint_auth_methods_supported: ?[]const []const u8 = null,
};

fn parseServerMetadata(
    raw: RawServerMetadata,
    expected_issuer: []const u8,
    diagnostics: *Diagnostics,
) Error!ServerMetadata {
    const issuer = raw.issuer orelse return fail(diagnostics, "AS metadata missing issuer", .{});
    if (!sameIssuer(issuer, expected_issuer)) return fail(diagnostics, "AS metadata issuer mismatch", .{});
    const auth_ep = try validateEndpoint(
        raw.authorization_endpoint orelse return fail(diagnostics, "AS metadata missing authorization_endpoint", .{}),
        "authorization_endpoint",
        diagnostics,
    );
    const token_ep = try validateEndpoint(
        raw.token_endpoint orelse return fail(diagnostics, "AS metadata missing token_endpoint", .{}),
        "token_endpoint",
        diagnostics,
    );
    const reg_ep = if (raw.registration_endpoint) |ep|
        if (ep.len > 0) try validateEndpoint(ep, "registration_endpoint", diagnostics) else null
    else
        null;

    if (!sliceContains(raw.code_challenge_methods_supported, "S256")) {
        return fail(diagnostics, "authorization server does not support PKCE S256", .{});
    }
    const auth_methods = raw.token_endpoint_auth_methods_supported;
    return .{
        .issuer = issuer,
        .authorization_endpoint = auth_ep,
        .token_endpoint = token_ep,
        .registration_endpoint = reg_ep,
        .iss_parameter_supported = raw.authorization_response_iss_parameter_supported,
        .supports_none_auth = if (auth_methods) |m| sliceContains(m, "none") else true,
        .supports_post_auth = if (auth_methods) |m| sliceContains(m, "client_secret_post") else false,
        .supports_basic_auth = if (auth_methods) |m| sliceContains(m, "client_secret_basic") else false,
    };
}

const RegisteredClient = struct {
    client_id: []const u8,
    client_secret: ?[]const u8 = null,
    token_auth_method: []const u8 = "none",
};

fn resolveClient(
    arena: Allocator,
    client: *http_client.Client,
    meta: ServerMetadata,
    redirect_uri: []const u8,
    cfg: ClientConfig,
    diagnostics: *Diagnostics,
) Error!RegisteredClient {
    if (cfg.client_id) |id| {
        const method: []const u8 = if (cfg.client_secret != null)
            (if (meta.supports_basic_auth and !meta.supports_post_auth) "client_secret_basic" else "client_secret_post")
        else
            "none";
        return .{
            .client_id = try arena.dupe(u8, id),
            .client_secret = if (cfg.client_secret) |s| try arena.dupe(u8, s) else null,
            .token_auth_method = method,
        };
    }
    const reg_url = meta.registration_endpoint orelse
        return fail(diagnostics, "server has no registration_endpoint; set oauth.client_id", .{});
    const auth_method: []const u8 = if (meta.supports_none_auth)
        "none"
    else if (meta.supports_post_auth)
        "client_secret_post"
    else
        "client_secret_basic";

    const body = try std.json.Stringify.valueAlloc(arena, .{
        .client_name = "jig",
        .redirect_uris = [_][]const u8{redirect_uri},
        .grant_types = [_][]const u8{ "authorization_code", "refresh_token" },
        .response_types = [_][]const u8{"code"},
        .token_endpoint_auth_method = auth_method,
    }, .{});
    const uri = std.Uri.parse(reg_url) catch return fail(diagnostics, "invalid registration endpoint", .{});
    const raw = try postJson(RawRegistration, arena, client, uri, body, diagnostics);
    const cid = raw.client_id orelse
        return fail(diagnostics, "dynamic registration response missing client_id", .{});
    if (cid.len == 0) return fail(diagnostics, "dynamic registration response has invalid client_id", .{});
    const secret = nonEmpty(raw.client_secret);
    const effective_method = nonEmpty(raw.token_endpoint_auth_method) orelse
        if (secret != null and std.mem.eql(u8, auth_method, "none")) "client_secret_post" else auth_method;
    return .{ .client_id = cid, .client_secret = secret, .token_auth_method = effective_method };
}

const RawRegistration = struct {
    client_id: ?[]const u8 = null,
    client_secret: ?[]const u8 = null,
    token_endpoint_auth_method: ?[]const u8 = null,
};

fn exchangeCode(
    self: *Flow,
    out_arena: Allocator,
    code: []const u8,
    now_ms: i64,
    diagnostics: *Diagnostics,
) Error!Grant {
    const uri = std.Uri.parse(self.server_meta.token_endpoint) catch {
        return fail(diagnostics, "invalid token endpoint", .{});
    };

    var form: std.ArrayList(u8) = .empty;
    try appendFormParam(out_arena, &form, "grant_type", "authorization_code", true);
    try appendFormParam(out_arena, &form, "code", code, false);
    try appendFormParam(out_arena, &form, "redirect_uri", self.redirect_uri, false);
    try appendFormParam(out_arena, &form, "code_verifier", &self.code_verifier, false);
    try appendFormParam(out_arena, &form, "resource", self.resource, false);

    const basic_header = try applyClientAuth(
        out_arena,
        &form,
        self.token_auth_method,
        self.client_id,
        self.client_secret,
    );

    const token = try postTokenRequest(out_arena, self.client, uri, form.items, basic_header, now_ms, diagnostics);
    return owned.dupe(out_arena, Grant{
        .access = token.access,
        .refresh = token.refresh,
        .expires = token.expires,
        .issuer = self.server_meta.issuer,
        .resource = self.resource,
        .token_endpoint = self.server_meta.token_endpoint,
        .client_id = self.client_id,
        .client_secret = self.client_secret,
        .token_auth_method = self.token_auth_method,
        .scope = token.scope orelse self.scope,
    });
}

fn applyClientAuth(
    arena: Allocator,
    form: *std.ArrayList(u8),
    auth_method: []const u8,
    client_id: []const u8,
    client_secret: ?[]const u8,
) Allocator.Error!?[]const u8 {
    if (std.mem.eql(u8, auth_method, "client_secret_basic")) {
        return try buildBasicAuth(arena, client_id, client_secret orelse "");
    }
    try appendFormParam(arena, form, "client_id", client_id, false);
    if (client_secret) |secret| try appendFormParam(arena, form, "client_secret", secret, false);
    return null;
}

const TokenResult = struct {
    access: []const u8,
    refresh: ?[]const u8 = null,
    expires: ?i64 = null,
    scope: ?[]const u8 = null,
};

const HttpResponse = struct {
    status: std.http.Status,
    body: []u8,
};

fn sendHttp(
    arena: Allocator,
    client: *http_client.Client,
    method: std.http.Method,
    uri: std.Uri,
    options: http_client.Client.RequestOptions,
    body: ?[]const u8,
    max_bytes: usize,
    diagnostics: *Diagnostics,
) Error!HttpResponse {
    var req = client.request(method, uri, options) catch |err| return mapHttpError(null, err, diagnostics);
    defer req.deinit();
    if (body) |bytes| {
        req.sendBodyComplete(bytes) catch |err| return mapHttpError(req.connection, err, diagnostics);
    } else {
        req.sendBodiless() catch |err| return mapHttpError(req.connection, err, diagnostics);
    }
    var response = req.receiveHead() catch |err| return mapHttpError(req.connection, err, diagnostics);
    var transfer: [8192]u8 = undefined;
    const reader = response.reader(&transfer);
    const resp_body = reader.allocRemaining(arena, .limited(max_bytes)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return mapHttpError(req.connection, err, diagnostics),
    };
    return .{ .status = response.head.status, .body = resp_body };
}

fn postTokenRequest(
    arena: Allocator,
    client: *http_client.Client,
    uri: std.Uri,
    form_body: []const u8,
    basic_auth: ?[]const u8,
    now_ms: i64,
    diagnostics: *Diagnostics,
) Error!TokenResult {
    var extra: [2]std.http.Header = undefined;
    var extra_len: usize = 1;
    extra[0] = .{ .name = "accept", .value = "application/json" };
    if (basic_auth) |val| {
        extra[1] = .{ .name = "authorization", .value = val };
        extra_len = 2;
    }
    const resp = try sendHttp(
        arena,
        client,
        .POST,
        uri,
        .{ .content_type = "application/x-www-form-urlencoded", .extra_headers = extra[0..extra_len] },
        form_body,
        max_token_bytes,
        diagnostics,
    );
    if (resp.status.class() != .success) {
        const msg = extractOAuthError(arena, resp.body) orelse std.mem.trim(u8, resp.body, &std.ascii.whitespace);
        const code = @backingInt(resp.status);
        diagnostics.print("token endpoint HTTP {d}: {s}", .{ code, msg });
        return if (http_client.isRetryable(code)) error.Transient else error.OAuth;
    }
    const RawToken = struct {
        access_token: ?[]const u8 = null,
        token_type: ?[]const u8 = null,
        refresh_token: ?[]const u8 = null,
        expires_in: ?std.json.Value = null,
        scope: ?[]const u8 = null,
    };
    const raw = std.json.parseFromSliceLeaky(RawToken, arena, resp.body, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return fail(diagnostics, "token response is not valid JSON", .{}),
    };
    const access = raw.access_token orelse return fail(diagnostics, "token response missing access_token", .{});
    if (access.len == 0 or !http_client.isValue(access)) {
        return fail(diagnostics, "token response has invalid access_token", .{});
    }
    if (raw.token_type) |tt| if (!std.ascii.eqlIgnoreCase(tt, "bearer")) {
        return fail(diagnostics, "unsupported token_type: {s}", .{tt});
    };
    const expires: ?i64 = if (raw.expires_in) |v| switch (v) {
        .integer => |secs| if (secs > 0) now_ms +| (secs *| 1000) else now_ms,
        .float => |secs| blk: {
            if (!std.math.isFinite(secs)) break :blk null;
            if (secs <= 0) break :blk now_ms;
            const max_secs: f64 = @floatFromInt(@divFloor(std.math.maxInt(i64), 1000));
            const ms: i64 = if (secs >= max_secs) std.math.maxInt(i64) else @intFromFloat(secs * 1000.0);
            break :blk now_ms +| ms;
        },
        else => null,
    } else null;
    return .{
        .access = access,
        .refresh = nonEmpty(raw.refresh_token),
        .expires = expires,
        .scope = nonEmpty(raw.scope),
    };
}

fn fetchJsonOptional(
    comptime T: type,
    arena: Allocator,
    client: *http_client.Client,
    uri: std.Uri,
    diagnostics: *Diagnostics,
) Error!?T {
    const resp = try sendHttp(
        arena,
        client,
        .GET,
        uri,
        .{ .extra_headers = &.{.{ .name = "accept", .value = "application/json" }} },
        null,
        max_metadata_bytes,
        diagnostics,
    );
    if (resp.status.class() != .success) return null;
    return std.json.parseFromSliceLeaky(T, arena, resp.body, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => null,
    };
}

fn postJson(
    comptime T: type,
    arena: Allocator,
    client: *http_client.Client,
    uri: std.Uri,
    body: []const u8,
    diagnostics: *Diagnostics,
) Error!T {
    const resp = try sendHttp(
        arena,
        client,
        .POST,
        uri,
        .{
            .content_type = "application/json",
            .extra_headers = &.{.{ .name = "accept", .value = "application/json" }},
        },
        body,
        max_metadata_bytes,
        diagnostics,
    );
    if (resp.status.class() != .success) {
        const msg = extractOAuthError(arena, resp.body) orelse std.mem.trim(u8, resp.body, &std.ascii.whitespace);
        return fail(diagnostics, "registration HTTP {d}: {s}", .{ @backingInt(resp.status), msg });
    }
    return std.json.parseFromSliceLeaky(T, arena, resp.body, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return fail(diagnostics, "registration response is not valid JSON", .{}),
    };
}

fn mapHttpError(
    connection: ?*http_client.Connection,
    err: anyerror,
    diagnostics: *Diagnostics,
) Error {
    const cause = http_client.Connection.unwrapError(connection, err);
    if (cause == error.Canceled) return error.Canceled;
    if (cause == error.OutOfMemory) return error.OutOfMemory;
    return diagnostics.failWith(error.Transient, "HTTP request failed: {s}", .{@errorName(cause)});
}

fn handleCallbackTask(gpa: Allocator, io: Io, stream: Io.net.Stream, slot: *Flow.CallbackSlot) void {
    defer _ = slot.active.fetchSub(1, .acq_rel);
    defer stream.close(io);
    const Done = union(enum) {
        handled: void,
        late: Io.Cancelable!void,
    };
    var buf: [2]Done = undefined;
    var select: Io.Select(Done) = .init(io, &buf);
    defer select.cancelDiscard();
    select.concurrent(.handled, handleCallbackBody, .{ gpa, io, stream, slot }) catch return;
    select.concurrent(.late, Io.sleep, .{ io, callback_read_timeout, .awake }) catch return;
    _ = select.await() catch return;
}

fn handleCallbackBody(gpa: Allocator, io: Io, stream: Io.net.Stream, slot: *Flow.CallbackSlot) void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var read_buf: [8192]u8 = undefined;
    var write_buf: [2048]u8 = undefined;
    var reader = stream.reader(io, &read_buf);
    var writer = stream.writer(io, &write_buf);
    var http: std.http.Server = .init(&reader.interface, &writer.interface);
    var request = http.receiveHead() catch return;
    const target = request.head.target;
    const qmark = std.mem.findScalar(u8, target, '?');
    const path = if (qmark) |i| target[0..i] else target;
    if (!std.mem.eql(u8, path, "/callback")) {
        // ziglint-ignore: Z026
        request.respond("Not Found\n", .{ .status = .not_found, .keep_alive = false }) catch {};
        return;
    }
    const query = if (qmark) |i| target[i + 1 ..] else "";
    const params = parseQuery(arena, query) catch return;
    const state = params.state orelse {
        // ziglint-ignore: Z026
        request.respond("Bad Request\n", .{ .status = .bad_request, .keep_alive = false }) catch {};
        return;
    };
    if (state.len != slot.expected_state.len or
        !std.crypto.timing_safe.eql([43]u8, state[0..43].*, slot.expected_state.*))
    {
        // Ignore mismatched states so local processes cannot spoof errors or abort login.
        // ziglint-ignore: Z026
        request.respond("Bad Request\n", .{ .status = .bad_request, .keep_alive = false }) catch {};
        return;
    }
    const failed = params.err != null or params.code == null;
    request.respond(if (failed) callback_failed_page else callback_complete_page, .{
        .status = if (failed) .bad_request else .ok,
        .keep_alive = false,
        .extra_headers = &.{
            .{ .name = "content-type", .value = "text/html; charset=utf-8" },
            .{ .name = "cache-control", .value = "no-store" },
            .{ .name = "content-security-policy", .value = "default-src 'none'; style-src 'unsafe-inline'" },
            .{ .name = "x-content-type-options", .value = "nosniff" },
        },
    }) catch {}; // ziglint-ignore: Z026 -- the browser may close the tab before the page is sent
    _ = slot.deliver(params);
}

fn parseQuery(arena: Allocator, query: []const u8) Allocator.Error!CallbackParams {
    var out: CallbackParams = .{};
    var pairs = std.mem.splitScalar(u8, query, '&');
    while (pairs.next()) |pair| {
        if (pair.len == 0) continue;
        const eq = std.mem.findScalar(u8, pair, '=') orelse continue;
        const key = try percentDecode(arena, pair[0..eq]);
        const val = try percentDecode(arena, pair[eq + 1 ..]);
        if (std.mem.eql(u8, key, "code")) {
            out.code = val;
        } else if (std.mem.eql(u8, key, "state")) {
            out.state = val;
        } else if (std.mem.eql(u8, key, "iss")) {
            out.iss = val;
        } else if (std.mem.eql(u8, key, "error")) {
            out.err = val;
        } else if (std.mem.eql(u8, key, "error_description")) {
            out.error_description = val;
        }
    }
    return out;
}

const AuthUrlParams = struct {
    endpoint: []const u8,
    client_id: []const u8,
    redirect_uri: []const u8,
    code_challenge: []const u8,
    state: []const u8,
    resource: []const u8,
    scope: ?[]const u8,
};

fn buildAuthUrl(arena: Allocator, p: AuthUrlParams) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, p.endpoint);
    const has_query = std.mem.findScalar(u8, p.endpoint, '?') != null;
    try out.append(arena, if (has_query) '&' else '?');
    try appendFormParam(arena, &out, "response_type", "code", true);
    try appendFormParam(arena, &out, "client_id", p.client_id, false);
    try appendFormParam(arena, &out, "redirect_uri", p.redirect_uri, false);
    try appendFormParam(arena, &out, "code_challenge", p.code_challenge, false);
    try appendFormParam(arena, &out, "code_challenge_method", "S256", false);
    try appendFormParam(arena, &out, "state", p.state, false);
    try appendFormParam(arena, &out, "resource", p.resource, false);
    if (p.scope) |sc| if (sc.len > 0) try appendFormParam(arena, &out, "scope", sc, false);
    return out.items;
}

fn selectScope(
    arena: Allocator,
    cfg: ClientConfig,
    challenge: ?Challenge,
    prm: ResourceMetadata,
) Allocator.Error!?[]const u8 {
    if (cfg.scopes.len > 0) return try std.mem.join(arena, " ", cfg.scopes);
    if (challenge) |ch| if (ch.scope) |sc| if (sc.len > 0) return try arena.dupe(u8, sc);
    if (prm.scopes) |sc| if (sc.len > 0) return sc;
    return null;
}

fn randomToken(io: Io, out: *[43]u8, diagnostics: *Diagnostics) Error!void {
    var raw: [32]u8 = undefined;
    io.randomSecure(&raw) catch return fail(diagnostics, "system random source unavailable", .{});
    _ = base64url.Encoder.encode(out, &raw);
}

fn pkceChallenge(verifier: *const [43]u8, out: *[43]u8) void {
    var digest: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(verifier, &digest, .{});
    _ = base64url.Encoder.encode(out, &digest);
}

fn formatOrigin(arena: Allocator, uri: std.Uri, diagnostics: *Diagnostics) Error![]const u8 {
    var host_buf: [256]u8 = undefined;
    const raw_host = uri.host.?.toRaw(&host_buf) catch return fail(diagnostics, "host is too long", .{});
    const host = unbracketHost(raw_host);
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, uri.scheme);
    try out.appendSlice(arena, "://");
    const has_colon = std.mem.findScalar(u8, host, ':') != null;
    if (has_colon) try out.append(arena, '[');
    try out.appendSlice(arena, host);
    if (has_colon) try out.append(arena, ']');
    if (uri.port) |p| try out.print(arena, ":{d}", .{p});
    return out.items;
}

fn sameIssuer(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, std.mem.trimEnd(u8, a, "/"), std.mem.trimEnd(u8, b, "/"));
}

fn nonEmpty(value: ?[]const u8) ?[]const u8 {
    const s = value orelse return null;
    return if (s.len > 0) s else null;
}

fn validateEndpoint(value: []const u8, name: []const u8, diagnostics: *Diagnostics) Error![]const u8 {
    if (value.len == 0) return fail(diagnostics, "AS metadata has invalid {s}", .{name});
    for (value) |byte| {
        if (byte <= 0x20 or byte >= 0x7f) return fail(diagnostics, "AS metadata has invalid {s}", .{name});
    }
    const uri = std.Uri.parse(value) catch return fail(diagnostics, "AS metadata has invalid {s}", .{name});
    if (!isAllowedEndpoint(uri)) return fail(diagnostics, "{s} must use HTTPS", .{name});
    return value;
}

fn sliceContains(items: []const []const u8, target: []const u8) bool {
    for (items) |item| if (std.mem.eql(u8, item, target)) return true;
    return false;
}

fn joinNonEmpty(arena: Allocator, items: []const []const u8) Allocator.Error!?[]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (items) |item| {
        if (item.len == 0) continue;
        if (out.items.len > 0) try out.append(arena, ' ');
        try out.appendSlice(arena, item);
    }
    return if (out.items.len > 0) out.items else null;
}

fn extractOAuthError(arena: Allocator, body: []const u8) ?[]const u8 {
    const ErrBody = struct { @"error": []const u8 = "", error_description: []const u8 = "" };
    const parsed = std.json.parseFromSliceLeaky(ErrBody, arena, body, .{
        .ignore_unknown_fields = true,
    }) catch return null;
    if (parsed.@"error".len > 0 and parsed.error_description.len > 0) {
        return arena.print("{s}: {s}", .{ parsed.@"error", parsed.error_description }) catch null;
    }
    if (parsed.error_description.len > 0) return parsed.error_description;
    if (parsed.@"error".len > 0) return parsed.@"error";
    return null;
}

fn appendFormParam(
    arena: Allocator,
    out: *std.ArrayList(u8),
    key: []const u8,
    value: []const u8,
    first: bool,
) Allocator.Error!void {
    if (!first) try out.append(arena, '&');
    try appendPercentEncoded(arena, out, key);
    try out.append(arena, '=');
    try appendPercentEncoded(arena, out, value);
}

fn appendPercentEncoded(arena: Allocator, out: *std.ArrayList(u8), text: []const u8) Allocator.Error!void {
    for (text) |b| {
        if (std.ascii.isAlphanumeric(b) or b == '-' or b == '.' or b == '_' or b == '~') {
            try out.append(arena, b);
        } else {
            try out.print(arena, "%{X:0>2}", .{b});
        }
    }
}

fn percentDecode(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    const copy = try arena.dupe(u8, text);
    for (copy) |*b| if (b.* == '+') {
        b.* = ' ';
    };
    return std.Uri.percentDecodeInPlace(copy);
}

fn buildBasicAuth(arena: Allocator, client_id: []const u8, client_secret: []const u8) Allocator.Error![]const u8 {
    var pair: std.ArrayList(u8) = .empty;
    try appendPercentEncoded(arena, &pair, client_id);
    try pair.append(arena, ':');
    try appendPercentEncoded(arena, &pair, client_secret);
    const raw = pair.items;
    const enc_len = std.base64.standard.Encoder.calcSize(raw.len);
    const buf = try arena.alloc(u8, "Basic ".len + enc_len);
    @memcpy(buf[0.."Basic ".len], "Basic ");
    _ = std.base64.standard.Encoder.encode(buf["Basic ".len..], raw);
    return buf;
}

const testing = std.testing;

test "parseChallenge extracts Bearer parameters including custom resource_metadata and scopes" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const custom_prm =
        "Bearer realm=\"OAuth\", error=\"invalid_token\", error_description=\"Missing token\", " ++
        "resource_metadata=\"https://app.example.com/.well-known/custom-protected-resource/mcp\"";
    const ch1 = (try parseChallenge(arena, custom_prm)).?;
    try testing.expectEqualStrings(
        "https://app.example.com/.well-known/custom-protected-resource/mcp",
        ch1.resource_metadata.?,
    );
    try testing.expectEqualStrings("invalid_token", ch1.err.?);
    try testing.expectEqualStrings("Missing token", ch1.error_description.?);

    const std_prm =
        "Basic realm=\"other\", Bearer realm=\"OAuth\", " ++
        "resource_metadata=\"https://mcp.example.com/.well-known/oauth-protected-resource/mcp\", " ++
        "scope=\"user:read account:read\"";
    const ch2 = (try parseChallenge(arena, std_prm)).?;
    try testing.expectEqualStrings(
        "https://mcp.example.com/.well-known/oauth-protected-resource/mcp",
        ch2.resource_metadata.?,
    );
    try testing.expectEqualStrings("user:read account:read", ch2.scope.?);

    try testing.expectEqual(null, try parseChallenge(arena, "Basic realm=\"foo\""));
}

test "canonicalResource normalizes URLs and isAllowedEndpoint enforces HTTPS outside loopback" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try testing.expectEqualStrings(
        "https://mcp.example.com/mcp",
        try canonicalResource(arena, "HTTPS://MCP.Example.com:443/mcp/?a=1#frag"),
    );
    try testing.expectEqualStrings(
        "http://127.0.0.1:8080/mcp",
        try canonicalResource(arena, "http://127.0.0.1:8080/mcp/"),
    );
    try testing.expectEqualStrings(
        "http://[::1]:8080/mcp",
        try canonicalResource(arena, "http://[::1]:8080/mcp/"),
    );
    try testing.expect(isAllowedEndpoint(try std.Uri.parse("https://example.com/oauth")));
    try testing.expect(isAllowedEndpoint(try std.Uri.parse("http://127.0.0.1:1234/oauth")));
    try testing.expect(isAllowedEndpoint(try std.Uri.parse("http://[::1]:8080/oauth")));
    try testing.expect(isAllowedEndpoint(try std.Uri.parse("http://localhost:8080/oauth")));
    try testing.expect(!isAllowedEndpoint(try std.Uri.parse("http://example.com/oauth")));

    var diag: Diagnostics = .{};
    try testing.expectEqualStrings(
        "https://example.com/authorize",
        try validateEndpoint("https://example.com/authorize", "authorization_endpoint", &diag),
    );
    for ([_][]const u8{
        "https://example.com/auth orize",
        "https://example.com/auth\norize",
        "https://example.com/auth\x1borize",
    }) |bad| {
        try testing.expectError(error.OAuth, validateEndpoint(bad, "authorization_endpoint", &diag));
    }
}

const FakeOAuthServer = struct {
    const State = struct {
        registered_redirect: []u8 = &.{},
        last_verifier: []u8 = &.{},
        last_resource: []u8 = &.{},
        refresh_count: u32 = 0,
    };

    io: Io,
    server: Io.net.Server,
    task: Io.Future(void),
    clients: Io.Group = .init,
    stopped: std.atomic.Value(bool) = .init(false),
    state: Locked(State) = .init(.{}),
    omit_s256: bool = false,
    advertise_iss: bool = true,
    rotate_refresh: bool = true,
    refresh_status: std.http.Status = .ok,
    custom_prm_only: bool = false,
    override_resource: ?[]const u8 = null,
    base_buf: [64]u8 = undefined,
    base_len: usize = 0,

    fn start(self: *FakeOAuthServer, io: Io) !void {
        const address: Io.net.IpAddress = try .parse("127.0.0.1", 0);
        self.* = .{
            .io = io,
            .server = address.listen(io, .{}) catch |err| switch (err) {
                error.Unexpected => return error.SkipZigTest,
                else => |e| return e,
            },
            .task = undefined,
        };
        const formatted = std.mem.print(
            &self.base_buf,
            "http://127.0.0.1:{d}",
            .{self.server.socket.address.getPort()},
        ) catch unreachable;
        self.base_len = formatted.len;
        self.task = try self.io.concurrent(serve, .{self});
    }

    fn deinit(self: *FakeOAuthServer) void {
        self.stopped.store(true, .release);
        self.task.cancel(self.io);
        self.clients.cancel(self.io);
        self.server.deinit(self.io);
        const state = &self.state.inner;
        if (state.registered_redirect.len > 0) testing.allocator.free(state.registered_redirect);
        if (state.last_verifier.len > 0) testing.allocator.free(state.last_verifier);
        if (state.last_resource.len > 0) testing.allocator.free(state.last_resource);
        self.* = undefined;
    }

    fn baseUrl(self: *const FakeOAuthServer) []const u8 {
        return self.base_buf[0..self.base_len];
    }

    fn serve(self: *FakeOAuthServer) void {
        while (!self.stopped.load(.acquire)) {
            const conn = self.server.accept(self.io) catch return;
            self.clients.concurrent(self.io, handle, .{ self, conn }) catch {
                conn.close(self.io);
            };
        }
    }

    fn handle(self: *FakeOAuthServer, conn: Io.net.Stream) void {
        defer conn.close(self.io);
        // ziglint-ignore: Z026
        self.answer(conn) catch {};
    }

    fn answer(self: *FakeOAuthServer, conn: Io.net.Stream) !void {
        var rbuf: [8192]u8 = undefined;
        var wbuf: [8192]u8 = undefined;
        var reader = conn.reader(self.io, &rbuf);
        var writer = conn.writer(self.io, &wbuf);
        var http: std.http.Server = .init(&reader.interface, &writer.interface);
        while (!self.stopped.load(.acquire)) {
            var req = http.receiveHead() catch return;
            var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            const target = req.head.target;
            const base = self.baseUrl();

            if (std.mem.eql(u8, target, "/.well-known/custom-prm/mcp") or
                (!self.custom_prm_only and std.mem.eql(u8, target, "/.well-known/oauth-protected-resource/mcp")))
            {
                const res_uri = self.override_resource orelse try arena.print("{s}/mcp", .{base});
                const body = try arena.print(
                    "{{\"resource\":\"{s}\",\"authorization_servers\":[\"{s}\"]," ++
                        "\"scopes_supported\":[\"user:read\",\"account:read\"]}}",
                    .{ res_uri, base },
                );
                try req.respond(body, .{
                    .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }},
                });
            } else if (std.mem.eql(u8, target, "/.well-known/oauth-authorization-server")) {
                const pkce = if (self.omit_s256) "[]" else "[\"S256\"]";
                const body = try arena.print(
                    "{{\"issuer\":\"{s}\",\"authorization_endpoint\":\"{s}/authorize\"," ++
                        "\"token_endpoint\":\"{s}/token\",\"registration_endpoint\":\"{s}/register\"," ++
                        "\"code_challenge_methods_supported\":{s}," ++
                        "\"token_endpoint_auth_methods_supported\":[\"none\"]," ++
                        "\"authorization_response_iss_parameter_supported\":{}}}",
                    .{ base, base, base, base, pkce, self.advertise_iss },
                );
                try req.respond(body, .{
                    .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }},
                });
            } else if (std.mem.eql(u8, target, "/register")) {
                var body_buf: [4096]u8 = undefined;
                const br = req.readerExpectNone(&body_buf);
                const raw = try br.allocRemaining(arena, .limited(64 * 1024));
                const doc = try std.json.parseFromSliceLeaky(std.json.Value, arena, raw, .{});
                const redir = doc.object.get("redirect_uris").?.array.items[0].string;
                {
                    const guard = self.state.lock(self.io);
                    defer guard.unlock(self.io);
                    if (guard.value.registered_redirect.len > 0) {
                        testing.allocator.free(guard.value.registered_redirect);
                    }
                    guard.value.registered_redirect = try testing.allocator.dupe(u8, redir);
                }
                try req.respond("{\"client_id\":\"dcr-client-1\",\"token_endpoint_auth_method\":\"none\"}", .{
                    .status = .created,
                    .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }},
                });
            } else if (std.mem.eql(u8, target, "/token")) {
                var body_buf: [4096]u8 = undefined;
                const br = req.readerExpectNone(&body_buf);
                const raw = try br.allocRemaining(arena, .limited(64 * 1024));
                try self.handleToken(arena, &req, raw);
            } else {
                try req.respond("not found", .{ .status = .not_found });
            }
        }
    }

    fn handleToken(self: *FakeOAuthServer, arena: Allocator, req: *std.http.Server.Request, raw: []const u8) !void {
        var grant: []const u8 = "";
        var verifier: []const u8 = "";
        var resource: []const u8 = "";
        var pairs = std.mem.splitScalar(u8, raw, '&');
        while (pairs.next()) |pair| {
            const eq = std.mem.findScalar(u8, pair, '=') orelse continue;
            const k = try percentDecode(arena, pair[0..eq]);
            const v = try percentDecode(arena, pair[eq + 1 ..]);
            if (std.mem.eql(u8, k, "grant_type")) grant = v;
            if (std.mem.eql(u8, k, "code_verifier")) verifier = v;
            if (std.mem.eql(u8, k, "resource")) resource = v;
        }
        {
            const guard = self.state.lock(self.io);
            defer guard.unlock(self.io);
            if (verifier.len > 0) {
                if (guard.value.last_verifier.len > 0) testing.allocator.free(guard.value.last_verifier);
                guard.value.last_verifier = try testing.allocator.dupe(u8, verifier);
            }
            if (resource.len > 0) {
                if (guard.value.last_resource.len > 0) testing.allocator.free(guard.value.last_resource);
                guard.value.last_resource = try testing.allocator.dupe(u8, resource);
            }
        }
        if (std.mem.eql(u8, grant, "authorization_code")) {
            const tok_body =
                "{\"access_token\":\"acc-1\",\"refresh_token\":\"ref-1\"," ++
                "\"token_type\":\"Bearer\",\"expires_in\":3600}";
            try req.respond(
                tok_body,
                .{ .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }} },
            );
        } else if (std.mem.eql(u8, grant, "refresh_token")) {
            const count = blk: {
                const guard = self.state.lock(self.io);
                defer guard.unlock(self.io);
                guard.value.refresh_count += 1;
                break :blk guard.value.refresh_count;
            };
            const body = if (self.rotate_refresh)
                try arena.print(
                    "{{\"access_token\":\"acc-{d}\",\"refresh_token\":\"ref-{d}\"," ++
                        "\"token_type\":\"Bearer\",\"expires_in\":1800}}",
                    .{ count + 1, count + 1 },
                )
            else
                try arena.print(
                    "{{\"access_token\":\"acc-{d}\",\"token_type\":\"Bearer\",\"expires_in\":1800}}",
                    .{count + 1},
                );
            try req.respond(body, .{
                .status = self.refresh_status,
                .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }},
            });
        } else {
            try req.respond("{\"error\":\"unsupported_grant_type\"}", .{ .status = .bad_request });
        }
    }
};

fn sendLoopbackCallback(client: *http_client.Client, url: []const u8) !void {
    const uri: std.Uri = try .parse(url);
    var req = try client.request(.GET, uri, .{});
    defer req.deinit();
    try req.sendBodiless();
    var resp = try req.receiveHead();
    var buf: [1024]u8 = undefined;
    _ = try resp.reader(&buf).discardRemaining();
}

test "OAuth 2.1 DCR, PKCE S256, loopback callback, iss check, and refresh round-trip" {
    var fake: FakeOAuthServer = undefined;
    try fake.start(testing.io);
    defer fake.deinit();

    var client: http_client.Client = .{ .allocator = testing.allocator, .io = testing.io };
    defer client.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const mcp_url = try arena.print("{s}/mcp", .{fake.baseUrl()});
    var diagnostics: Diagnostics = .{};
    var flow = try startLogin(testing.allocator, testing.io, &client, mcp_url, null, .{}, &diagnostics);
    defer flow.deinit();

    try testing.expect(std.mem.find(u8, flow.authorization_url, "code_challenge_method=S256") != null);
    try testing.expect(std.mem.find(u8, flow.authorization_url, "client_id=dcr-client-1") != null);

    // Open an idle speculative TCP socket, send /favicon.ico and a spoofed
    // bad-state error, then send the real callback. None of the noise may block
    // or abort the login.
    const cb_url = try arena.print(
        "{s}?code=code-123&state={s}&iss={s}",
        .{ flow.redirect_uri, flow.state, fake.baseUrl() },
    );
    const cb_port = flow.server.socket.address.getPort();
    const Sender = struct {
        fn send(io: Io, port: u16, redir: []const u8, full_cb: []const u8) void {
            const addr: Io.net.IpAddress = Io.net.IpAddress.parse("127.0.0.1", port) catch return;
            var idle = addr.connect(io, .{ .mode = .stream }) catch return;
            defer idle.close(io);

            var c: http_client.Client = .{ .allocator = testing.allocator, .io = io };
            defer c.deinit();
            const prefix_end = std.mem.find(u8, redir, "/callback").?;
            var buf: [256]u8 = undefined;
            const fav = std.mem.print(&buf, "{s}/favicon.ico", .{redir[0..prefix_end]}) catch return;
            // ziglint-ignore: Z026
            sendLoopbackCallback(&c, fav) catch {};
            const spoof = std.mem.print(&buf, "{s}?error=access_denied&state=wrong", .{redir}) catch return;
            // ziglint-ignore: Z026
            sendLoopbackCallback(&c, spoof) catch {};
            // ziglint-ignore: Z026
            sendLoopbackCallback(&c, full_cb) catch {};
        }
    };
    var bg = try testing.io.concurrent(Sender.send, .{ testing.io, cb_port, flow.redirect_uri, cb_url });
    defer bg.cancel(testing.io);

    const stored = try flow.waitAndExchange(arena, 10_000, .fromSeconds(5), &diagnostics);
    bg.await(testing.io);
    try testing.expectEqualStrings("acc-1", stored.access);
    try testing.expectEqualStrings("ref-1", stored.refresh.?);
    try testing.expectEqual(@as(i64, 10_000 + 3600 * 1000), stored.expires.?);
    try testing.expectEqualStrings(mcp_url, stored.resource.?);
    try testing.expectEqualStrings(&flow.code_verifier, fake.state.inner.last_verifier);
    try testing.expectEqualStrings(mcp_url, fake.state.inner.last_resource);

    const refreshed = try refresh(arena, &client, stored, 20_000, &diagnostics);
    try testing.expectEqualStrings("acc-2", refreshed.access);
    try testing.expectEqualStrings("ref-2", refreshed.refresh.?);

    fake.rotate_refresh = false;
    const refreshed2 = try refresh(arena, &client, refreshed, 30_000, &diagnostics);
    try testing.expectEqualStrings("acc-3", refreshed2.access);
    try testing.expectEqualStrings("ref-2", refreshed2.refresh.?);
}

const LoopbackReply = struct {
    status: std.http.Status,
    content_type: []const u8,
    cache_control: []const u8,
    body: []const u8,
};

fn fetchLoopbackCallback(arena: Allocator, io: Io, url: []const u8) !LoopbackReply {
    var client: http_client.Client = .{ .allocator = testing.allocator, .io = io };
    defer client.deinit();
    var req = try client.request(.GET, try std.Uri.parse(url), .{});
    defer req.deinit();
    try req.sendBodiless();
    var resp = try req.receiveHead();
    const status = resp.head.status;
    const content_type = try arena.dupe(u8, resp.head.content_type orelse "");
    var cache_control: []const u8 = "";
    var headers = resp.head.iterateHeaders();
    while (headers.next()) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, "cache-control")) {
            cache_control = try arena.dupe(u8, header.value);
        }
    }
    var transfer: [1024]u8 = undefined;
    const body = try resp.reader(&transfer).allocRemaining(arena, .limited(16 * 1024));
    return .{ .status = status, .content_type = content_type, .cache_control = cache_control, .body = body };
}

test "a token refresh can be repeated only after a temporary HTTP error" {
    var fake: FakeOAuthServer = undefined;
    try fake.start(testing.io);
    defer fake.deinit();
    var client: http_client.Client = .{ .allocator = testing.allocator, .io = testing.io };
    defer client.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const stored: Grant = .{
        .access = "acc-1",
        .refresh = "ref-1",
        .expires = 0,
        .token_endpoint = try arena.print("{s}/token", .{fake.baseUrl()}),
        .client_id = "dcr-client-1",
        .token_auth_method = "none",
    };
    const cases = [_]struct { std.http.Status, Error }{
        .{ .service_unavailable, error.Transient }, .{ .not_implemented, error.OAuth }, .{ .bad_request, error.OAuth },
    };
    for (cases) |case| {
        fake.refresh_status, const expected = case;
        var diagnostics: Diagnostics = .{};
        try testing.expectError(expected, refresh(arena, &client, stored, 0, &diagnostics));
    }
}

test "loopback callback answers with the complete page or the failed page" {
    var fake: FakeOAuthServer = undefined;
    try fake.start(testing.io);
    defer fake.deinit();

    var client: http_client.Client = .{ .allocator = testing.allocator, .io = testing.io };
    defer client.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var reply_arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer reply_arena_state.deinit();
    const reply_arena = reply_arena_state.allocator();
    const mcp_url = try arena.print("{s}/mcp", .{fake.baseUrl()});
    var diagnostics: Diagnostics = .{};

    var denied = try startLogin(testing.allocator, testing.io, &client, mcp_url, null, .{}, &diagnostics);
    defer denied.deinit();
    const denied_url = try arena.print("{s}?error=access_denied&state={s}", .{ denied.redirect_uri, denied.state });
    var denied_fetch = try testing.io.concurrent(fetchLoopbackCallback, .{ reply_arena, testing.io, denied_url });
    defer _ = denied_fetch.cancel(testing.io) catch {};
    try testing.expectError(error.OAuth, denied.waitAndExchange(arena, 10_000, .fromSeconds(5), &diagnostics));
    const failed = try denied_fetch.await(testing.io);
    try testing.expectEqual(std.http.Status.bad_request, failed.status);
    try testing.expectEqualStrings("text/html; charset=utf-8", failed.content_type);
    try testing.expectEqualStrings("no-store", failed.cache_control);
    try testing.expectEqualStrings(callback_failed_page, failed.body);

    var missing = try startLogin(testing.allocator, testing.io, &client, mcp_url, null, .{}, &diagnostics);
    defer missing.deinit();
    const missing_url = try arena.print("{s}?state={s}", .{ missing.redirect_uri, missing.state });
    var missing_fetch = try testing.io.concurrent(fetchLoopbackCallback, .{ reply_arena, testing.io, missing_url });
    defer _ = missing_fetch.cancel(testing.io) catch {};
    try testing.expectError(error.OAuth, missing.waitAndExchange(arena, 10_000, .fromSeconds(5), &diagnostics));
    const missing_reply = try missing_fetch.await(testing.io);
    try testing.expectEqual(std.http.Status.bad_request, missing_reply.status);
    try testing.expectEqualStrings(callback_failed_page, missing_reply.body);

    var granted = try startLogin(testing.allocator, testing.io, &client, mcp_url, null, .{}, &diagnostics);
    defer granted.deinit();
    const granted_url = try arena.print(
        "{s}?code=code-123&state={s}&iss={s}",
        .{ granted.redirect_uri, granted.state, fake.baseUrl() },
    );
    var granted_fetch = try testing.io.concurrent(fetchLoopbackCallback, .{ reply_arena, testing.io, granted_url });
    defer _ = granted_fetch.cancel(testing.io) catch {};
    _ = try granted.waitAndExchange(arena, 10_000, .fromSeconds(5), &diagnostics);
    const complete = try granted_fetch.await(testing.io);
    try testing.expectEqual(std.http.Status.ok, complete.status);
    try testing.expectEqualStrings("text/html; charset=utf-8", complete.content_type);
    try testing.expectEqualStrings("no-store", complete.cache_control);
    try testing.expectEqualStrings(callback_complete_page, complete.body);
}

test "callback pages are at most 4 KiB and load nothing from the network" {
    for ([_][]const u8{ callback_complete_page, callback_failed_page }) |page| {
        try testing.expect(page.len <= 4096);
        for ([_][]const u8{ "://", "<script", "<link", "<img", "url(", "@import" }) |needle| {
            try testing.expect(std.mem.find(u8, page, needle) == null);
        }
    }
}

test "OAuth 2.1 rejects foreign PRM resource, missing S256, and iss mismatch" {
    var fake: FakeOAuthServer = undefined;
    try fake.start(testing.io);
    defer fake.deinit();

    var client: http_client.Client = .{ .allocator = testing.allocator, .io = testing.io };
    defer client.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const mcp_url = try arena.print("{s}/mcp", .{fake.baseUrl()});

    fake.override_resource = "https://mcp.other.example/mcp";
    var diagnostics: Diagnostics = .{};
    try testing.expectError(
        error.OAuth,
        startLogin(testing.allocator, testing.io, &client, mcp_url, null, .{}, &diagnostics),
    );
    try testing.expect(std.mem.find(u8, diagnostics.message(), "does not match server URL") != null);

    // Same-origin prefix resource (like Cloudflare Access origin PRM) must pass.
    fake.override_resource = fake.baseUrl();
    var ok_prefix = try startLogin(testing.allocator, testing.io, &client, mcp_url, null, .{}, &diagnostics);
    ok_prefix.deinit();
    fake.override_resource = null;

    fake.omit_s256 = true;
    try testing.expectError(
        error.OAuth,
        startLogin(testing.allocator, testing.io, &client, mcp_url, null, .{}, &diagnostics),
    );
    try testing.expect(std.mem.find(u8, diagnostics.message(), "S256") != null);

    fake.omit_s256 = false;
    fake.custom_prm_only = true;
    const foreign_challenge: Challenge = .{
        .resource_metadata = "https://other.example/.well-known/oauth-protected-resource",
    };
    try testing.expectError(
        error.OAuth,
        startLogin(testing.allocator, testing.io, &client, mcp_url, foreign_challenge, .{}, &diagnostics),
    );
    try testing.expect(std.mem.find(u8, diagnostics.message(), "protected resource metadata not found") != null);

    const challenge: Challenge = .{
        .resource_metadata = try arena.print("{s}/.well-known/custom-prm/mcp", .{fake.baseUrl()}),
    };
    var flow = try startLogin(testing.allocator, testing.io, &client, mcp_url, challenge, .{}, &diagnostics);
    defer flow.deinit();

    const bad_iss = try arena.print(
        "{s}?code=code-123&state={s}&iss=https://evil.example",
        .{ flow.redirect_uri, flow.state },
    );
    const SendOne = struct {
        fn run(io: Io, u: []const u8) void {
            var c: http_client.Client = .{ .allocator = testing.allocator, .io = io };
            defer c.deinit();
            // ziglint-ignore: Z026
            sendLoopbackCallback(&c, u) catch {};
        }
    };
    var bg = try testing.io.concurrent(SendOne.run, .{ testing.io, bad_iss });
    defer bg.cancel(testing.io);
    try testing.expectError(error.OAuth, flow.waitAndExchange(arena, 0, .fromSeconds(5), &diagnostics));
    bg.await(testing.io);
    try testing.expect(std.mem.find(u8, diagnostics.message(), "issuer mismatch") != null);
}

test "any WWW-Authenticate value parses to a challenge or to none" {
    try helpers.fuzzBytes(1024, parseAnyChallenge, &.{
        "Bearer realm=\"OAuth\", error=\"invalid_token\", resource_metadata=\"https://a.example/.well-known/r\"",
        "Basic realm=\"x\", Bearer scope=\"read write\"",
        "bearer",
    });
}

fn parseAnyChallenge(header_value: []const u8) anyerror!void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    _ = try parseChallenge(arena_state.allocator(), header_value);
}
