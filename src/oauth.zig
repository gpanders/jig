//! OAuth 2.1 authorization code flow with PKCE S256, RFC 9728/8414 metadata
//! discovery, RFC 7591 Dynamic Client Registration, and token refresh.

const std = @import("std");
const config = @import("config.zig");
const http_client = @import("http.zig");
const provider = @import("provider.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const Sha256 = std.crypto.hash.sha2.Sha256;
const base64url = std.base64.url_safe_no_pad;

const max_metadata_bytes = 256 * 1024;
const max_token_bytes = 256 * 1024;
const callback_read_timeout: Io.Duration = .fromSeconds(5);
const max_concurrent_callbacks: u32 = 16;

pub const Diagnostics = provider.Diagnostics;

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
        lock: Io.Mutex = .init,
        ready: Io.Event = .unset,
        active: std.atomic.Value(u32) = .init(0),
        params: ?CallbackParams = null,
        arena_state: std.heap.ArenaAllocator,

        fn deliver(self: *CallbackSlot, params: CallbackParams) bool {
            self.lock.lockUncancelable(self.io);
            defer self.lock.unlock(self.io);
            if (self.params != null) return false;
            const arena = self.arena_state.allocator();
            self.params = .{
                .code = if (params.code) |v| arena.dupe(u8, v) catch return false else null,
                .state = if (params.state) |v| arena.dupe(u8, v) catch return false else null,
                .iss = if (params.iss) |v| arena.dupe(u8, v) catch return false else null,
                .err = if (params.err) |v| arena.dupe(u8, v) catch return false else null,
                .error_description = if (params.error_description) |v| arena.dupe(u8, v) catch return false else null,
            };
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
        const found = slot.params orelse return error.Timeout;
        return .{
            .code = if (found.code) |v| try arena.dupe(u8, v) else null,
            .state = if (found.state) |v| try arena.dupe(u8, v) else null,
            .iss = if (found.iss) |v| try arena.dupe(u8, v) else null,
            .err = if (found.err) |v| try arena.dupe(u8, v) else null,
            .error_description = if (found.error_description) |v| try arena.dupe(u8, v) else null,
        };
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
    var basic_header: ?[]const u8 = null;
    if (std.mem.eql(u8, auth_method, "client_secret_basic")) {
        basic_header = try buildBasicAuth(out_arena, client_id, stored.client_secret orelse "");
    } else {
        try appendFormParam(out_arena, &form, "client_id", client_id, false);
        if (stored.client_secret) |secret| try appendFormParam(out_arena, &form, "client_secret", secret, false);
    }

    const token = try postTokenRequest(out_arena, client, uri, form.items, basic_header, now_ms, diagnostics);
    return .{
        .access = token.access,
        .refresh = token.refresh orelse try out_arena.dupe(u8, refresh_token),
        .expires = token.expires,
        .issuer = if (stored.issuer) |v| try out_arena.dupe(u8, v) else null,
        .resource = if (stored.resource) |v| try out_arena.dupe(u8, v) else null,
        .token_endpoint = try out_arena.dupe(u8, token_endpoint),
        .client_id = try out_arena.dupe(u8, client_id),
        .client_secret = if (stored.client_secret) |v| try out_arena.dupe(u8, v) else null,
        .token_auth_method = try out_arena.dupe(u8, auth_method),
        .scope = token.scope orelse if (stored.scope) |v| try out_arena.dupe(u8, v) else null,
    };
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
        return try arena.dupe(u8, s[0..end]);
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
            if (config.sameOrigin(mcp_uri, meta_uri)) {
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
        const doc = try fetchJsonOptional(arena, client, uri, diagnostics) orelse continue;
        if (doc != .object) continue;
        return parseResourceMetadata(arena, doc.object, canonical, diagnostics);
    }
    return fail(diagnostics, "protected resource metadata not found for {s}", .{canonical});
}

fn isResourcePrefix(arena: Allocator, advertised: []const u8, canonical: []const u8) Allocator.Error!bool {
    const norm = canonicalResource(arena, advertised) catch return false;
    if (std.mem.eql(u8, norm, canonical)) return true;
    const adv_uri = std.Uri.parse(norm) catch return false;
    const can_uri = std.Uri.parse(canonical) catch return false;
    if (!config.sameOrigin(adv_uri, can_uri)) return false;
    if (norm.len >= canonical.len) return false;
    return std.mem.startsWith(u8, canonical, norm) and canonical[norm.len] == '/';
}

fn parseResourceMetadata(
    arena: Allocator,
    obj: std.json.ObjectMap,
    canonical: []const u8,
    diagnostics: *Diagnostics,
) Error!ResourceMetadata {
    const resource = if (obj.get("resource")) |v| blk: {
        if (v != .string or v.string.len == 0) {
            return fail(diagnostics, "protected resource metadata has invalid resource", .{});
        }
        if (!try isResourcePrefix(arena, v.string, canonical)) {
            return fail(diagnostics, "protected resource metadata resource does not match server URL", .{});
        }
        break :blk try arena.dupe(u8, v.string);
    } else canonical;
    const servers = obj.get("authorization_servers") orelse
        return fail(diagnostics, "protected resource metadata missing authorization_servers", .{});
    if (servers != .array or servers.array.items.len == 0) {
        return fail(diagnostics, "protected resource metadata has no authorization servers", .{});
    }
    const first = servers.array.items[0];
    if (first != .string or first.string.len == 0) {
        return fail(diagnostics, "invalid authorization server URL in metadata", .{});
    }
    const as_uri = std.Uri.parse(first.string) catch
        return fail(diagnostics, "invalid authorization server URL in metadata", .{});
    if (!isAllowedEndpoint(as_uri)) {
        return fail(diagnostics, "authorization server must use HTTPS", .{});
    }
    var scopes: ?[]const u8 = null;
    if (obj.get("scopes_supported")) |sc| if (sc == .array and sc.array.items.len > 0) {
        scopes = try joinStringArray(arena, sc.array.items);
    };
    return .{
        .resource = resource,
        .authorization_server = try arena.dupe(u8, first.string),
        .scopes = scopes,
    };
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
        const doc = try fetchJsonOptional(arena, client, uri, diagnostics) orelse continue;
        if (doc != .object) continue;
        return parseServerMetadata(arena, doc.object, issuer_url, diagnostics);
    }
    return fail(diagnostics, "authorization server metadata not found for {s}", .{issuer_url});
}

fn parseServerMetadata(
    arena: Allocator,
    obj: std.json.ObjectMap,
    expected_issuer: []const u8,
    diagnostics: *Diagnostics,
) Error!ServerMetadata {
    const issuer_val = obj.get("issuer") orelse return fail(diagnostics, "AS metadata missing issuer", .{});
    if (issuer_val != .string or !sameIssuer(issuer_val.string, expected_issuer)) {
        return fail(diagnostics, "AS metadata issuer mismatch", .{});
    }
    const auth_ep = try requireEndpoint(arena, obj, "authorization_endpoint", diagnostics);
    const token_ep = try requireEndpoint(arena, obj, "token_endpoint", diagnostics);
    const reg_ep = try optionalEndpoint(arena, obj, "registration_endpoint", diagnostics);

    const methods = obj.get("code_challenge_methods_supported") orelse
        return fail(diagnostics, "authorization server does not advertise PKCE S256", .{});
    if (!arrayContainsString(methods, "S256")) {
        return fail(diagnostics, "authorization server does not support PKCE S256", .{});
    }

    const iss_supported = if (obj.get("authorization_response_iss_parameter_supported")) |v|
        v == .bool and v.bool
    else
        false;
    var supports_none = true;
    var supports_post = false;
    var supports_basic = false;
    if (obj.get("token_endpoint_auth_methods_supported")) |auth_methods| if (auth_methods == .array) {
        supports_none = arrayContainsString(auth_methods, "none");
        supports_post = arrayContainsString(auth_methods, "client_secret_post");
        supports_basic = arrayContainsString(auth_methods, "client_secret_basic");
    };
    return .{
        .issuer = try arena.dupe(u8, issuer_val.string),
        .authorization_endpoint = auth_ep,
        .token_endpoint = token_ep,
        .registration_endpoint = reg_ep,
        .iss_parameter_supported = iss_supported,
        .supports_none_auth = supports_none,
        .supports_post_auth = supports_post,
        .supports_basic_auth = supports_basic,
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
    const doc = try postJson(arena, client, uri, body, diagnostics);
    if (doc != .object) return fail(diagnostics, "invalid dynamic registration response", .{});
    const cid = doc.object.get("client_id") orelse
        return fail(diagnostics, "dynamic registration response missing client_id", .{});
    if (cid != .string or cid.string.len == 0) {
        return fail(diagnostics, "dynamic registration response has invalid client_id", .{});
    }
    const secret = if (doc.object.get("client_secret")) |v|
        if (v == .string and v.string.len > 0) try arena.dupe(u8, v.string) else null
    else
        null;
    const effective_method = if (doc.object.get("token_endpoint_auth_method")) |v|
        if (v == .string and v.string.len > 0) try arena.dupe(u8, v.string) else auth_method
    else if (secret != null and std.mem.eql(u8, auth_method, "none"))
        "client_secret_post"
    else
        auth_method;
    return .{
        .client_id = try arena.dupe(u8, cid.string),
        .client_secret = secret,
        .token_auth_method = effective_method,
    };
}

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

    var basic_header: ?[]const u8 = null;
    if (std.mem.eql(u8, self.token_auth_method, "client_secret_basic")) {
        basic_header = try buildBasicAuth(out_arena, self.client_id, self.client_secret orelse "");
    } else {
        try appendFormParam(out_arena, &form, "client_id", self.client_id, false);
        if (self.client_secret) |secret| try appendFormParam(out_arena, &form, "client_secret", secret, false);
    }

    const token = try postTokenRequest(out_arena, self.client, uri, form.items, basic_header, now_ms, diagnostics);
    return .{
        .access = token.access,
        .refresh = token.refresh,
        .expires = token.expires,
        .issuer = try out_arena.dupe(u8, self.server_meta.issuer),
        .resource = try out_arena.dupe(u8, self.resource),
        .token_endpoint = try out_arena.dupe(u8, self.server_meta.token_endpoint),
        .client_id = try out_arena.dupe(u8, self.client_id),
        .client_secret = if (self.client_secret) |s| try out_arena.dupe(u8, s) else null,
        .token_auth_method = try out_arena.dupe(u8, self.token_auth_method),
        .scope = token.scope orelse if (self.scope) |sc| try out_arena.dupe(u8, sc) else null,
    };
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
        if (code == 408 or
            code == 429 or (code >= 500 and code <= 504) or (code >= 520 and code <= 524) or code == 529)
        {
            return error.Transient;
        }
        return error.OAuth;
    }
    const doc = std.json.parseFromSliceLeaky(std.json.Value, arena, resp.body, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return fail(diagnostics, "token response is not valid JSON", .{}),
    };
    if (doc != .object) return fail(diagnostics, "token response is not a JSON object", .{});
    const access = doc.object.get("access_token") orelse
        return fail(diagnostics, "token response missing access_token", .{});
    if (access != .string or access.string.len == 0 or !config.isValue(access.string)) {
        return fail(diagnostics, "token response has invalid access_token", .{});
    }
    if (doc.object.get("token_type")) |tt| if (tt == .string and !std.ascii.eqlIgnoreCase(tt.string, "bearer")) {
        return fail(diagnostics, "unsupported token_type: {s}", .{tt.string});
    };
    const refresh_tok = if (doc.object.get("refresh_token")) |v|
        if (v == .string and v.string.len > 0) try arena.dupe(u8, v.string) else null
    else
        null;
    const expires: ?i64 = if (doc.object.get("expires_in")) |v| switch (v) {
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
    const scope = if (doc.object.get("scope")) |v|
        if (v == .string and v.string.len > 0) try arena.dupe(u8, v.string) else null
    else
        null;
    return .{
        .access = try arena.dupe(u8, access.string),
        .refresh = refresh_tok,
        .expires = expires,
        .scope = scope,
    };
}

fn fetchJsonOptional(
    arena: Allocator,
    client: *http_client.Client,
    uri: std.Uri,
    diagnostics: *Diagnostics,
) Error!?std.json.Value {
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
    return std.json.parseFromSliceLeaky(std.json.Value, arena, resp.body, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => null,
    };
}

fn postJson(
    arena: Allocator,
    client: *http_client.Client,
    uri: std.Uri,
    body: []const u8,
    diagnostics: *Diagnostics,
) Error!std.json.Value {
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
    return std.json.parseFromSliceLeaky(std.json.Value, arena, resp.body, .{}) catch |err| switch (err) {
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
    const html = if (params.err != null)
        "<!doctype html><html><body><h3>Authentication failed.</h3><p>You can close this tab.</p></body></html>"
    else
        "<!doctype html><html><body><h3>Authentication complete.</h3><p>You can close this tab.</p></body></html>";
    request.respond(html, .{
        .status = if (params.err != null) .bad_request else .ok,
        .keep_alive = false,
        .extra_headers = &.{.{ .name = "content-type", .value = "text/html; charset=utf-8" }},
    }) catch {}; // ziglint-ignore: Z026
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

fn requireEndpoint(
    arena: Allocator,
    obj: std.json.ObjectMap,
    name: []const u8,
    diagnostics: *Diagnostics,
) Error![]const u8 {
    const val = obj.get(name) orelse return fail(diagnostics, "AS metadata missing {s}", .{name});
    if (val != .string or val.string.len == 0) return fail(diagnostics, "AS metadata has invalid {s}", .{name});
    const uri = std.Uri.parse(val.string) catch return fail(diagnostics, "AS metadata has invalid {s}", .{name});
    if (!isAllowedEndpoint(uri)) return fail(diagnostics, "{s} must use HTTPS", .{name});
    return try arena.dupe(u8, val.string);
}

fn optionalEndpoint(
    arena: Allocator,
    obj: std.json.ObjectMap,
    name: []const u8,
    diagnostics: *Diagnostics,
) Error!?[]const u8 {
    const val = obj.get(name) orelse return null;
    if (val == .null) return null;
    if (val != .string or val.string.len == 0) return null;
    const uri = std.Uri.parse(val.string) catch return fail(diagnostics, "AS metadata has invalid {s}", .{name});
    if (!isAllowedEndpoint(uri)) return fail(diagnostics, "{s} must use HTTPS", .{name});
    return try arena.dupe(u8, val.string);
}

fn arrayContainsString(val: std.json.Value, target: []const u8) bool {
    if (val != .array) return false;
    for (val.array.items) |item| {
        if (item == .string and std.mem.eql(u8, item.string, target)) return true;
    }
    return false;
}

fn joinStringArray(arena: Allocator, items: []const std.json.Value) Allocator.Error!?[]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (items) |item| {
        if (item != .string or item.string.len == 0) continue;
        if (out.items.len > 0) try out.append(arena, ' ');
        try out.appendSlice(arena, item.string);
    }
    if (out.items.len == 0) return null;
    return out.items;
}

fn extractOAuthError(arena: Allocator, body: []const u8) ?[]const u8 {
    const doc = std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{}) catch return null;
    if (doc != .object) return null;
    const code = if (doc.object.get("error")) |v| if (v == .string) v.string else "" else "";
    const desc = if (doc.object.get("error_description")) |v| if (v == .string) v.string else "" else "";
    if (code.len > 0 and desc.len > 0) return arena.print("{s}: {s}", .{ code, desc }) catch null;
    if (desc.len > 0) return desc;
    if (code.len > 0) return code;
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
}

const FakeOAuthServer = struct {
    server: Io.net.Server,
    task: Io.Future(void),
    clients: Io.Group = .init,
    stopped: std.atomic.Value(bool) = .init(false),
    lock: Io.Mutex = .init,
    omit_s256: bool = false,
    advertise_iss: bool = true,
    rotate_refresh: bool = true,
    custom_prm_only: bool = false,
    override_resource: ?[]const u8 = null,
    registered_redirect: []u8 = &.{},
    last_verifier: []u8 = &.{},
    last_resource: []u8 = &.{},
    refresh_count: u32 = 0,
    base_buf: [64]u8 = undefined,
    base_len: usize = 0,

    fn start(self: *FakeOAuthServer) !void {
        const address: Io.net.IpAddress = try .parse("127.0.0.1", 0);
        self.* = .{
            .server = address.listen(testing.io, .{}) catch |err| switch (err) {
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
        self.task = try testing.io.concurrent(serve, .{self});
    }

    fn deinit(self: *FakeOAuthServer) void {
        self.stopped.store(true, .release);
        self.task.cancel(testing.io);
        self.clients.cancel(testing.io);
        self.server.deinit(testing.io);
        if (self.registered_redirect.len > 0) testing.allocator.free(self.registered_redirect);
        if (self.last_verifier.len > 0) testing.allocator.free(self.last_verifier);
        if (self.last_resource.len > 0) testing.allocator.free(self.last_resource);
        self.* = undefined;
    }

    fn baseUrl(self: *const FakeOAuthServer) []const u8 {
        return self.base_buf[0..self.base_len];
    }

    fn serve(self: *FakeOAuthServer) void {
        while (!self.stopped.load(.acquire)) {
            const conn = self.server.accept(testing.io) catch return;
            self.clients.concurrent(testing.io, handle, .{ self, conn }) catch {
                conn.close(testing.io);
            };
        }
    }

    fn handle(self: *FakeOAuthServer, conn: Io.net.Stream) void {
        defer conn.close(testing.io);
        // ziglint-ignore: Z026
        self.answer(conn) catch {};
    }

    fn answer(self: *FakeOAuthServer, conn: Io.net.Stream) !void {
        var rbuf: [8192]u8 = undefined;
        var wbuf: [8192]u8 = undefined;
        var reader = conn.reader(testing.io, &rbuf);
        var writer = conn.writer(testing.io, &wbuf);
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
                    self.lock.lockUncancelable(testing.io);
                    defer self.lock.unlock(testing.io);
                    if (self.registered_redirect.len > 0) testing.allocator.free(self.registered_redirect);
                    self.registered_redirect = try testing.allocator.dupe(u8, redir);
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
            self.lock.lockUncancelable(testing.io);
            defer self.lock.unlock(testing.io);
            if (verifier.len > 0) {
                if (self.last_verifier.len > 0) testing.allocator.free(self.last_verifier);
                self.last_verifier = try testing.allocator.dupe(u8, verifier);
            }
            if (resource.len > 0) {
                if (self.last_resource.len > 0) testing.allocator.free(self.last_resource);
                self.last_resource = try testing.allocator.dupe(u8, resource);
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
            self.lock.lockUncancelable(testing.io);
            self.refresh_count += 1;
            const count = self.refresh_count;
            self.lock.unlock(testing.io);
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
                .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }},
            });
        } else {
            try req.respond("{\"error\":\"unsupported_grant_type\"}", .{ .status = .bad_request });
        }
    }
};

fn sendLoopbackCallback(client: *http_client.Client, url: []const u8) !void {
    const uri = try std.Uri.parse(url);
    var req = try client.request(.GET, uri, .{});
    defer req.deinit();
    try req.sendBodiless();
    var resp = try req.receiveHead();
    var buf: [1024]u8 = undefined;
    _ = try resp.reader(&buf).discardRemaining();
}

test "OAuth 2.1 DCR, PKCE S256, loopback callback, iss check, and refresh round-trip" {
    var fake: FakeOAuthServer = undefined;
    try fake.start();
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
        fn send(port: u16, redir: []const u8, full_cb: []const u8) void {
            const addr: Io.net.IpAddress = Io.net.IpAddress.parse("127.0.0.1", port) catch return;
            var idle = addr.connect(testing.io, .{ .mode = .stream }) catch return;
            defer idle.close(testing.io);

            var c: http_client.Client = .{ .allocator = testing.allocator, .io = testing.io };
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
    var bg = try testing.io.concurrent(Sender.send, .{ cb_port, flow.redirect_uri, cb_url });
    defer bg.cancel(testing.io);

    const stored = try flow.waitAndExchange(arena, 10_000, .fromSeconds(5), &diagnostics);
    bg.await(testing.io);
    try testing.expectEqualStrings("acc-1", stored.access);
    try testing.expectEqualStrings("ref-1", stored.refresh.?);
    try testing.expectEqual(@as(i64, 10_000 + 3600 * 1000), stored.expires.?);
    try testing.expectEqualStrings(mcp_url, stored.resource.?);
    try testing.expectEqualStrings(&flow.code_verifier, fake.last_verifier);
    try testing.expectEqualStrings(mcp_url, fake.last_resource);

    const refreshed = try refresh(arena, &client, stored, 20_000, &diagnostics);
    try testing.expectEqualStrings("acc-2", refreshed.access);
    try testing.expectEqualStrings("ref-2", refreshed.refresh.?);

    fake.rotate_refresh = false;
    const refreshed2 = try refresh(arena, &client, refreshed, 30_000, &diagnostics);
    try testing.expectEqualStrings("acc-3", refreshed2.access);
    try testing.expectEqualStrings("ref-2", refreshed2.refresh.?);
}

test "OAuth 2.1 rejects foreign PRM resource, missing S256, and iss mismatch" {
    var fake: FakeOAuthServer = undefined;
    try fake.start();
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
        fn run(u: []const u8) void {
            var c: http_client.Client = .{ .allocator = testing.allocator, .io = testing.io };
            defer c.deinit();
            // ziglint-ignore: Z026
            sendLoopbackCallback(&c, u) catch {};
        }
    };
    var bg = try testing.io.concurrent(SendOne.run, .{bad_iss});
    defer bg.cancel(testing.io);
    try testing.expectError(error.OAuth, flow.waitAndExchange(arena, 0, .fromSeconds(5), &diagnostics));
    bg.await(testing.io);
    try testing.expect(std.mem.find(u8, diagnostics.message(), "issuer mismatch") != null);
}
