//! The providers, the models and the defaults of jig.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Environ = std.process.Environ;

const trace = @import("../base/trace.zig");
const http = @import("../net/http.zig");
const meter = @import("../protocol/meter.zig");
const protocol = @import("../protocol/protocol.zig");
const models = @import("models.zig");

pub const Header = struct { name: []const u8, value: []const u8 };

pub const CredentialHeader = models.CredentialHeader;

pub const Levels = std.enums.EnumFieldStruct(protocol.Level, ?[]const u8, @as(?[]const u8, null));

pub const Model = struct {
    /// The short name that a user types and a UI shows.
    name: []const u8,
    /// The model's name in the provider's API.
    id: []const u8,
    /// Where the model is asked, resolved against the url of its provider.
    /// Null for the url of the provider. Expanded as that url is.
    url: ?[]const u8 = null,
    /// Null for the shape of the provider.
    shape: ?models.Shape = null,
    /// Wins over the options of the provider, field by field.
    chat_completions: models.ChatCompletionsOptions = .{},
    /// Wins over the options of the provider, field by field.
    responses: models.ResponsesOptions = .{},
    /// Wins over the options of the provider, field by field.
    anthropic: models.AnthropicOptions = .{},
    levels: Levels = .{},
    /// In tokens. Zero when unknown.
    context_window: u32 = 0,
    /// The most tokens one reply may hold. Null takes `default_max_output`,
    /// since a server default can be too small for a tool call that writes a file.
    max_output: ?u32 = null,
    compaction: models.CompactionLimits = .{},
    cost: ?meter.Cost = null,
    /// Prompt cache TTL in seconds. Null inherits the provider's `cache_ttl`.
    cache_ttl: ?u32 = null,
    /// Came from a catalog.
    remote: bool = false,
    /// Whether the model accepts images in tool results.
    images: bool = false,
};

/// A provider as it is given.
pub const ProviderEntry = struct {
    name: []const u8,
    /// The shape of a model that sets none.
    shape: models.Shape = .chat_completions,
    /// Provider URL (`${NAME}` expands env var NAME; `${NAME:-text}` falls
    /// back to `text` when unset or empty).
    url: []const u8,
    /// The header that carries the id of the session.
    session_header: ?[]const u8 = null,
    /// Sent with every request. A value is expanded as `url` is.
    headers: []const Header = &.{},
    /// Where the credential goes. Null for the default of each API shape.
    /// A header in `headers` with the same name wins.
    credential_header: ?CredentialHeader = null,
    chat_completions: models.ChatCompletionsOptions = .{},
    responses: models.ResponsesOptions = .{},
    anthropic: models.AnthropicOptions = .{},
    /// Default prompt cache TTL in seconds for models that omit `cache_ttl`.
    cache_ttl: ?u32 = null,
    models: []const Model = &.{},
    /// Where more models come from.
    catalog: ?Catalog = null,
};

/// A list of models that a server keeps.
pub const Catalog = struct {
    /// Resolved against the url of the provider and expanded as a model url is.
    url: []const u8,
    /// Sent with the request, expanded as provider headers are.
    headers: []const Header = &.{},
    /// Sends the provider credential also to a url at another origin.
    credential: bool = false,
    /// A Lua function that turns the decoded body into models. Null reads the
    /// default form for the provider shape (OpenAI or Gemini), or `models.dev`
    /// for the global catalog.
    parse: ?i32 = null,
};

/// The providers and models that jig has without an `init.lua`.
/// The AI Gateway provider also has the models of Workers AI. The gateway
/// rejects raw audio, so it has none of the transcription models.
pub const builtin_providers: []const ProviderEntry = blk: {
    const listed: []const ProviderEntry = @import("providers.zon");
    var all = listed[0..listed.len].*;
    const workers_ai = for (listed) |entry| {
        if (std.mem.eql(u8, entry.name, "workers-ai")) break entry;
    } else unreachable;
    var shared: []const Model = &.{};
    for (workers_ai.models) |model| {
        const shape = model.shape orelse workers_ai.shape;
        if (shape.kind() != .transcription) shared = shared ++ .{model};
    }
    for (&all) |*entry| {
        if (std.mem.eql(u8, entry.name, "cloudflare-ai-gateway")) {
            entry.models = shared ++ entry.models;
        }
    }
    const built = all;
    break :blk &built;
};

/// The credential of a provider, or why it has none.
pub const Credential = struct {
    provider: []const u8,
    token: ?[]const u8 = null,
    /// True while the token is resolving asynchronously from an auth command.
    pending: bool = false,
    vars: std.array_hash_map.String([]const u8) = .empty,
    /// Why there is no token. The provider cannot be used.
    problem: ?[]const u8 = null,
    /// The credential is not there, rather than broken, so the provider
    /// is left out without a notice.
    missing: bool = false,
};

/// Inputs used to construct the resolved `Config`.
pub const Input = struct {
    providers: []const ProviderEntry = builtin_providers,
    /// A provider without one sends no token.
    credentials: []const Credential = &.{},
};

/// The name that jig keeps for its scripted provider.
pub const fake_provider = "fake";

/// The most tokens one reply may hold when a model sets no `max_output`.
pub const default_max_output: u32 = 16 * 1024;

/// Where jig finds metadata for models that their providers do not describe.
pub const default_models_catalog: Catalog = .{ .url = "https://models.dev/api.json" };

/// A provider that can be used.
pub const Provider = struct {
    name: []const u8,
    url: []const u8,
    /// Null when the provider takes none.
    token: ?[]const u8,
    /// Null for the default of each API shape.
    credential_header: ?CredentialHeader,
    session_header: ?[]const u8,
    headers: []const Header,
    catalog: ?CatalogRequest = null,

    /// How the catalog of a provider is asked for. A url with the origin of
    /// the provider gets its headers and its credential, another url only
    /// the headers of the catalog.
    pub const CatalogRequest = struct {
        url: []const u8,
        /// The header that carries the credential. Null sends none.
        credential: ?Header,
        /// Header placement to populate when a pending credential resolves.
        credential_header: ?CredentialHeader = null,
        headers: []const Header,
        parse: ?i32,
    };
};

pub const Config = struct {
    /// The models of all providers, also of the ones that cannot be used.
    models: []const models.Entry,
    /// Only the providers that can be used.
    providers: []const Provider,
    unavailable: []const Unavailable,
    /// Configuration warnings and errors, one line per notice.
    notices: []const []const u8,

    pub const Unavailable = struct { name: []const u8, reason: []const u8 };

    pub fn provider(self: *const Config, name: []const u8) ?*const Provider {
        for (self.providers) |*candidate| {
            if (std.mem.eql(u8, candidate.name, name)) {
                return candidate;
            }
        }
        return null;
    }

    /// Why the provider with this name cannot be used, or null when it is
    /// not among the unavailable ones.
    pub fn whyNot(self: *const Config, name: []const u8) ?[]const u8 {
        for (self.unavailable) |candidate| {
            if (std.mem.eql(u8, candidate.name, name)) {
                return candidate.reason;
            }
        }
        return null;
    }
};

/// The config of `input`, with providers and models in the order of their
/// names. The result lives in `arena`, in `input` and in `env`.
pub fn build(
    arena: Allocator,
    input: Input,
    env: *const Environ.Map,
) error{OutOfMemory}!Config {
    const span = trace.begin("config.build");
    defer span.end();
    var notices: std.ArrayList([]const u8) = .empty;
    const given = try arena.dupe(ProviderEntry, input.providers);
    // Stable, so that of two entries with one name, the first comes first.
    std.sort.insertion(ProviderEntry, given, {}, byName(ProviderEntry));

    var entries: std.ArrayList(models.Entry) = .empty;
    var usable: std.ArrayList(Provider) = .empty;
    var unavailable: std.ArrayList(Config.Unavailable) = .empty;
    for (given) |entry| {
        if (std.mem.eql(u8, entry.name, fake_provider)) {
            try notices.append(
                arena,
                try arena.print("the provider name {s} is taken; choose another", .{
                    fake_provider,
                }),
            );
            continue;
        }
        const sorted = try arena.dupe(Model, entry.models);
        std.sort.heap(Model, sorted, {}, byName(Model));
        const first = entries.items.len;
        for (sorted) |model| {
            const shape = model.shape orelse entry.shape;
            var known: models.Entry = .{
                .name = model.name,
                .id = model.id,
                .provider = entry.name,
                .shape = shape,
                .chat_completions = merge(
                    models.ChatCompletionsOptions,
                    entry.chat_completions,
                    model.chat_completions,
                ),
                .responses = merge(models.ResponsesOptions, entry.responses, model.responses),
                .anthropic = merge(models.AnthropicOptions, entry.anthropic, model.anthropic),
                .context_window = model.context_window,
                .max_output = if (shape.kind() == .chat) model.max_output orelse default_max_output else 0,
                .compaction = model.compaction,
                .cost = model.cost,
                .cache_ttl = model.cache_ttl orelse entry.cache_ttl,
                .remote = model.remote,
                .images = model.images,
            };
            inline for (comptime std.enums.values(protocol.Level)) |level| {
                known.levels.set(level, @field(model.levels, @tagName(level)));
            }
            try entries.append(arena, known);
        }

        const credential: Credential = for (input.credentials) |candidate| {
            if (std.mem.eql(u8, candidate.provider, entry.name)) break candidate;
        } else .{ .provider = entry.name };
        var missing: []const u8 = undefined;
        var left_out: std.ArrayList(LeftOut) = .empty;
        const resolved = resolve(
            arena,
            entry,
            sorted,
            entries.items[first..],
            credential,
            env,
            &missing,
            &left_out,
        );
        var kept = first;
        for (entries.items[first..], 0..) |known, at| {
            const dropped = for (left_out.items) |out| {
                if (out.at == at) break true;
            } else false;
            if (dropped) continue;
            entries.items[kept] = known;
            kept += 1;
        }
        entries.shrinkRetainingCapacity(kept);
        for (left_out.items) |out| {
            try notices.append(
                arena,
                try arena.print("the model {s} of the catalog of {s} is left out: {s}", .{
                    sorted[out.at].name,
                    entry.name,
                    out.reason,
                }),
            );
        }
        if (resolved) |provider| {
            try usable.append(arena, provider);
        } else |err| {
            const reason = switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.NotSet => try arena.print("{s} is not set", .{missing}),
                error.BadUrl => if (missing.len > 0)
                    try arena.print("the url of its model {s} is not valid", .{missing})
                else
                    "its url is not valid",
                error.NoCredential => credential.problem.?,
                error.BadCatalogUrl => "the url of its catalog is not valid",
                error.BadHeaderName => "a header name is not valid",
                error.BadHeaderValue => try arena.print(
                    "the value of its header {s} is not valid",
                    .{missing},
                ),
                error.BadToken => "its credential is not a valid header value",
                error.BadScheme => "the scheme of its credential header is not valid",
            };
            try unavailable.append(arena, .{ .name = entry.name, .reason = reason });
            if (err == error.NoCredential and credential.missing) continue;
            try notices.append(
                arena,
                try arena.print("the provider {s} is not available: {s}", .{
                    entry.name,
                    reason,
                }),
            );
        }
    }
    return .{
        .models = entries.items,
        .providers = usable.items,
        .unavailable = unavailable.items,
        .notices = notices.items,
    };
}

fn byName(comptime T: type) fn (void, T, T) bool {
    return struct {
        fn lessThan(_: void, a: T, b: T) bool {
            return std.mem.lessThan(u8, a.name, b.name);
        }
    }.lessThan;
}

/// `over` with each null field taken from `base`.
fn merge(comptime T: type, base: T, over: T) T {
    var merged = over;
    inline for (@typeInfo(T).@"struct".field_names) |name| {
        if (@field(merged, name) == null) {
            @field(merged, name) = @field(base, name);
        }
    }
    return merged;
}

/// The request for the global model catalog, with the variables of its url and
/// headers expanded. It sends no credential.
pub fn buildGlobalCatalog(
    arena: Allocator,
    source: Catalog,
    env: *const Environ.Map,
) ResolveError!Provider.CatalogRequest {
    var missing: []const u8 = "";
    const vars: Vars = .{ .env = env };
    const url = try httpUrl(try expandVars(arena, source.url, vars, &missing));
    return .{
        .url = url,
        .credential = null,
        .credential_header = null,
        .headers = try expandHeaders(arena, source.headers, vars, &missing),
        .parse = source.parse,
    };
}

/// A model of a catalog that jig cannot use, by its place among the models.
const LeftOut = struct { at: usize, reason: []const u8 };

pub const ResolveError = error{
    OutOfMemory,
    NotSet,
    BadUrl,
    BadCatalogUrl,
    NoCredential,
    BadHeaderName,
    BadHeaderValue,
    BadToken,
    BadScheme,
};

/// Resolves provider `entry` and the URLs of its `models` in `known`. On
/// `error.NotSet`, sets `missing` to the unset env var; on `error.BadUrl`, to
/// the model name (or empty for the provider); on `error.BadHeaderValue`, to
/// the header name.
fn resolve(
    arena: Allocator,
    entry: ProviderEntry,
    given: []const Model,
    known: []models.Entry,
    credential: Credential,
    env: *const Environ.Map,
    missing: *[]const u8,
    left_out: *std.ArrayList(LeftOut),
) ResolveError!Provider {
    if (credential.problem != null) return error.NoCredential;
    const token = credential.token;
    missing.* = "";

    const vars: Vars = .{ .env = env, .stored = credential.vars };
    const url = try providerUrl(try expandVars(arena, entry.url, vars, missing));
    const base = std.Uri.parse(url) catch unreachable;
    const headers = try expandHeaders(arena, entry.headers, vars, missing);
    if (entry.session_header) |name| if (!http.isToken(name)) return error.BadHeaderName;
    if (entry.credential_header) |placement| {
        if (!http.isToken(placement.name)) return error.BadHeaderName;
        if (placement.scheme) |scheme| if (!http.isToken(scheme)) return error.BadScheme;
    }
    if (token) |value| if (!http.isValue(value)) return error.BadToken;
    // A url from a catalog could take the credential and the headers to another server.
    const sends_credentials = token != null or credential.pending or headers.len > 0 or entry.session_header != null;
    const urls = try arena.alloc(?[]const u8, given.len);
    for (given, urls, 0..) |model, *slot, at| {
        slot.* = null;
        const reference = model.url orelse continue;
        slot.* = modelUrl(
            arena,
            base,
            reference,
            vars,
            model.remote and sends_credentials,
            missing,
        ) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            if (!model.remote) return switch (err) {
                error.NotSet => error.NotSet,
                // Only a model of a catalog is held to the origin of its provider.
                error.BadUrl, error.OtherOrigin => {
                    missing.* = model.name;
                    return error.BadUrl;
                },
                error.OutOfMemory => error.OutOfMemory,
            };
            const reason = switch (err) {
                error.NotSet => try arena.print("{s} is not set", .{missing.*}),
                error.OtherOrigin => "it is at another origin than its provider",
                else => "its url is not valid",
            };
            try left_out.append(arena, .{ .at = at, .reason = reason });
            continue;
        };
    }
    missing.* = "";
    var catalog: ?Provider.CatalogRequest = null;
    if (entry.catalog) |source| {
        const resolved = resolveUrl(
            arena,
            base,
            try expandVars(arena, source.url, vars, missing),
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.BadUrl => return error.BadCatalogUrl,
        };
        const catalog_url = httpUrl(resolved) catch return error.BadCatalogUrl;
        const own = try expandHeaders(arena, source.headers, vars, missing);
        const trusted = http.sameOrigin(
            base,
            std.Uri.parse(catalog_url) catch return error.BadCatalogUrl,
        );
        var sent: std.ArrayList(Header) = .empty;
        if (trusted) try sent.appendSlice(arena, headers);
        try sent.appendSlice(arena, own);
        const placement = entry.credential_header orelse models.defaultCredentialHeader(entry.shape);
        var with: ?Header = null;
        var pending_header: ?CredentialHeader = null;
        if ((trusted or source.credential) and !hasHeader(sent.items, placement.name)) {
            if (token) |value| {
                with = .{
                    .name = placement.name,
                    .value = if (placement.scheme) |scheme|
                        try arena.print("{s} {s}", .{ scheme, value })
                    else
                        value,
                };
            } else if (credential.pending) {
                pending_header = placement;
            }
        }
        catalog = .{
            .url = catalog_url,
            .credential = with,
            .credential_header = pending_header,
            .headers = sent.items,
            .parse = source.parse,
        };
    }

    for (urls, known) |resolved, *slot| if (resolved) |text| {
        slot.url = text;
    };

    return .{
        .name = entry.name,
        .url = url,
        .token = token,
        .credential_header = entry.credential_header,
        .session_header = entry.session_header,
        .headers = headers,
        .catalog = catalog,
    };
}

/// The url of a model at `reference`. With `guarded`, only one with the
/// origin of `base`.
fn modelUrl(
    arena: Allocator,
    base: std.Uri,
    reference: []const u8,
    vars: Vars,
    guarded: bool,
    missing: *[]const u8,
) error{
    OutOfMemory,
    NotSet,
    BadUrl,
    OtherOrigin,
}![]const u8 {
    const resolved = try providerUrl(
        try resolveUrl(arena, base, try expandVars(arena, reference, vars, missing)),
    );

    if (guarded and !http.sameOrigin(base, std.Uri.parse(resolved) catch unreachable)) {
        return error.OtherOrigin;
    }

    return resolved;
}

/// `text` when it is an http, https, ws, or wss url.
pub fn providerUrl(text: []const u8) error{BadUrl}![]const u8 {
    const uri = std.Uri.parse(text) catch return error.BadUrl;

    const ok_scheme = std.mem.eql(u8, uri.scheme, "http") or
        std.mem.eql(u8, uri.scheme, "https") or
        std.mem.eql(u8, uri.scheme, "ws") or
        std.mem.eql(u8, uri.scheme, "wss");
    if (!ok_scheme) return error.BadUrl;
    if (uri.host == null) return error.BadUrl;

    return text;
}

/// `text` when it is an http or https url.
pub fn httpUrl(text: []const u8) error{BadUrl}![]const u8 {
    const uri = std.Uri.parse(text) catch return error.BadUrl;

    if (!std.mem.eql(u8, uri.scheme, "http") and !std.mem.eql(u8, uri.scheme, "https")) {
        return error.BadUrl;
    }

    if (uri.host == null) return error.BadUrl;

    return text;
}

/// Whether a header in `headers` has the name `name`, in any case.
pub fn hasHeader(headers: []const Header, name: []const u8) bool {
    for (headers) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, name)) return true;
    }
    return false;
}

/// `headers` with their values expanded and checked.
fn expandHeaders(
    arena: Allocator,
    headers: []const Header,
    vars: Vars,
    missing: *[]const u8,
) ResolveError![]const Header {
    const out = try arena.alloc(Header, headers.len);
    for (out, headers) |*header, source| {
        if (!http.isToken(source.name)) return error.BadHeaderName;
        header.* = .{
            .name = source.name,
            .value = try expandVars(arena, source.value, vars, missing),
        };
        if (!http.isValue(header.value)) {
            missing.* = source.name;
            return error.BadHeaderValue;
        }
    }
    return out;
}

/// `reference` resolved against `base`, as a browser resolves a link.
fn resolveUrl(
    arena: Allocator,
    base: std.Uri,
    reference: []const u8,
) error{ OutOfMemory, BadUrl }![]const u8 {
    var buffer = try arena.alloc(u8, reference.len * 2 + base.path.percent_encoded.len + 1);
    @memcpy(buffer[0..reference.len], reference);
    const resolved = base.resolveInPlace(reference.len, &buffer) catch return error.BadUrl;
    return arena.print("{f}", .{resolved});
}

/// Iterator over vars in the format ${VAR} in the given string. Vars can have an optional fallback value using the
/// syntax ${VAR:-fallback}.
pub const VarIterator = struct {
    /// Borrowed reference to the underlying string.
    str: []const u8,

    /// Current position of the iterator in the string.
    pos: usize,

    pub const Value = struct {
        name: []const u8,
        fallback: ?[]const u8,
        start: usize,
        end: usize,
    };

    pub fn init(str: []const u8) VarIterator {
        return .{ .str = str, .pos = 0 };
    }

    pub fn next(self: *VarIterator) ?Value {
        if (self.pos >= self.str.len) {
            return null;
        }

        const start = std.mem.findPos(u8, self.str, self.pos, "${") orelse return null;
        const end = std.mem.findScalarPos(u8, self.str, start, '}') orelse return null;

        const inner = self.str[start + 2 .. end];
        const split = std.mem.find(u8, inner, ":-");
        const name = inner[0 .. split orelse inner.len];
        const fallback = if (split) |at| inner[at + 2 ..] else null;

        self.pos = end;

        return .{
            .name = name,
            .fallback = fallback,
            .start = start,
            .end = end + 1,
        };
    }
};

test VarIterator {
    {
        const str = "https://example.com/${SOME_VAR}/foo/${BAZ:-default}";
        var it: VarIterator = .init(str);

        {
            const next = it.next().?;
            try testing.expectEqualStrings("SOME_VAR", next.name);
            try testing.expect(next.fallback == null);
            try testing.expectEqual(20, next.start);
            try testing.expectEqual(31, next.end);
        }

        {
            const next = it.next().?;
            try testing.expectEqualStrings("BAZ", next.name);
            try testing.expectEqualStrings("default", next.fallback.?);
            try testing.expectEqual(36, next.start);
            try testing.expectEqual(51, next.end);
        }

        try testing.expect(it.next() == null);
        try testing.expect(it.next() == null);
    }

    {
        const str = "";
        var it: VarIterator = .init(str);

        try testing.expect(it.next() == null);
    }

    {
        const str = "no vars";
        var it: VarIterator = .init(str);

        try testing.expect(it.next() == null);
    }

    {
        const str = "${OPEN_";
        var it: VarIterator = .init(str);

        try testing.expect(it.next() == null);
    }

    {
        const str = "OPEN}";
        var it: VarIterator = .init(str);

        try testing.expect(it.next() == null);
    }
}

/// Lookup table for `${VAR}`s. Checks the environment first then the stored vars in the credential file.
pub const Vars = struct {
    env: *const Environ.Map,
    stored: std.array_hash_map.String([]const u8) = .empty,

    fn get(self: Vars, name: []const u8) ?[]const u8 {
        return self.env.get(name) orelse self.stored.get(name);
    }
};

fn expandVars(
    arena: Allocator,
    text: []const u8,
    vars: Vars,
    missing: *[]const u8,
) error{ OutOfMemory, NotSet }![]const u8 {
    var it: VarIterator = .init(text);
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (it.next()) |v| {
        try out.appendSlice(arena, text[i..v.start]);
        const value = vars.get(v.name);
        if (value != null and (v.fallback == null or value.?.len > 0)) {
            try out.appendSlice(arena, value.?);
        } else if (v.fallback) |fallback| {
            try out.appendSlice(arena, fallback);
        } else {
            missing.* = v.name;
            return error.NotSet;
        }
        i = v.end;
    }
    try out.appendSlice(arena, text[i..]);
    return out.items;
}

/// `text` with the value of the environment variable NAME in the place of
/// each `${NAME}`. `${NAME:-text}` expands to `text` when NAME is not set or
/// empty. With `error.NotSet`, `missing` is the name of the variable.
pub fn expand(
    arena: Allocator,
    text: []const u8,
    env: *const Environ.Map,
    missing: *[]const u8,
) error{ OutOfMemory, NotSet }![]const u8 {
    return expandVars(arena, text, .{ .env = env }, missing);
}

const testing = std.testing;

const Fixture = struct {
    arena_state: std.heap.ArenaAllocator,
    env: Environ.Map,

    fn init(self: *Fixture, variables: []const [2][]const u8) !void {
        self.arena_state = .init(testing.allocator);
        self.env = .init(testing.allocator);
        for (variables) |variable| try self.env.put(variable[0], variable[1]);
    }

    fn deinit(self: *Fixture) void {
        self.env.deinit();
        self.arena_state.deinit();
        self.* = undefined;
    }

    fn build(self: *Fixture, input: Input) !Config {
        return config.build(self.arena_state.allocator(), input, &self.env);
    }
};

const config = @This();
const builtin_env = [_][2][]const u8{
    .{ "CLOUDFLARE_ACCOUNT_ID", "acct" },
    .{ "CLOUDFLARE_API_TOKEN", "secret" },
};
const builtin_credentials = [_]Credential{
    .{ .provider = "workers-ai", .token = "secret" },
    .{ .provider = "cloudflare-ai-gateway", .token = "secret" },
};

test "built-in config provides Workers AI models" {
    var fixture: Fixture = undefined;
    try fixture.init(&builtin_env);
    defer fixture.deinit();
    const built = try fixture.build(.{ .credentials = &builtin_credentials });

    try testing.expectEqual(0, built.notices.len);

    const deepseek = built.models[models.indexOf(built.models, "workers-ai/deepseek-v4.1-flash-1214").?];
    try testing.expectEqualStrings("@cf/deepseek-ai/deepseek-v4.1-flash-1214", deepseek.id);
    try testing.expectEqual(1_048_576, deepseek.context_window);
    try testing.expectEqual(16 * 1024, deepseek.max_output);
    try testing.expectEqual(
        meter.Cost{ .input = 0.30, .output = 1.20, .cache_read = 0.006 },
        deepseek.cost.?,
    );
    try testing.expectEqualStrings("none", deepseek.levels.get(.off).?);
    try testing.expectEqual(null, deepseek.levels.get(.medium));
    try testing.expectEqualStrings("max", deepseek.levels.get(.max).?);

    try testing.expect(deepseek.images);

    const qwen = built.models[models.indexOf(built.models, "workers-ai/qwen3.8-27b").?];
    try testing.expectEqualStrings("@cf/qwen/qwen3.8-27b", qwen.id);
    try testing.expectEqual(262_144, qwen.context_window);
    try testing.expectEqual(meter.Cost{ .input = 0.45, .output = 3.2, .cache_read = 0.05 }, qwen.cost.?);
    try testing.expectEqual(null, qwen.levels.get(.high));
    try testing.expectEqualStrings("xhigh", qwen.levels.get(.max).?);

    const oss = built.models[models.indexOf(built.models, "workers-ai/gpt-oss-120b").?];
    try testing.expectEqualStrings("@cf/openai/gpt-oss-120b", oss.id);
    try testing.expectEqual(128_000, oss.context_window);
    try testing.expectEqual(meter.Cost{ .input = 0.35, .output = 0.75, .cache_read = 0.35 }, oss.cost.?);
    try testing.expectEqual(null, oss.levels.get(.off));
    try testing.expectEqualStrings("medium", oss.levels.get(.medium).?);
    try testing.expect(!oss.images);

    try testing.expectEqual(models.Shape.chat_completions, oss.shape);
    const provider = built.provider("workers-ai").?;
    try testing.expectEqualStrings(
        "https://api.cloudflare.com/client/v4/accounts/acct/ai/v1/chat/completions",
        provider.url,
    );
    try testing.expectEqualStrings("secret", provider.token.?);
    try testing.expectEqualStrings("x-session-affinity", provider.session_header.?);
    try testing.expectEqualStrings("authorization", provider.credential_header.?.name);
    try testing.expectEqualStrings("Bearer", provider.credential_header.?.scheme.?);
}

test "Workers AI and AI Gateway provide the Clef classifiers" {
    var fixture: Fixture = undefined;
    try fixture.init(&builtin_env);
    defer fixture.deinit();
    const built = try fixture.build(.{ .credentials = &builtin_credentials });
    for ([_][]const u8{ "workers-ai/clef-2", "cloudflare-ai-gateway/clef-2" }) |name| {
        const clef = built.models[models.indexOf(built.models, name).?];
        try testing.expectEqual(models.Shape.Kind.classifier, clef.shape.kind());
        try testing.expectEqual(0, clef.max_output);
        try testing.expectEqualStrings(
            "https://api.cloudflare.com/client/v4/accounts/acct/ai/run/@cf/cloudflare/clef-2",
            clef.url,
        );
    }
}

test "Workers AI provides Deepgram Nova-3 for transcription and AI Gateway does not" {
    var fixture: Fixture = undefined;
    try fixture.init(&builtin_env);
    defer fixture.deinit();
    const built = try fixture.build(.{ .credentials = &builtin_credentials });
    const nova = built.models[models.indexOf(built.models, "workers-ai/nova-3").?];
    try testing.expectEqual(models.Shape.deepgram_listen, nova.shape);
    try testing.expectEqualStrings(
        "https://api.cloudflare.com/client/v4/accounts/acct/ai/run/@cf/deepgram/nova-3?smart_format=true",
        nova.url,
    );
    try testing.expectEqual(null, models.indexOf(built.models, "cloudflare-ai-gateway/nova-3"));
}

test "built-in AI Gateway provider expands id and routes Anthropic and OpenAI models" {
    var fixture: Fixture = undefined;
    try fixture.init(&builtin_env);
    defer fixture.deinit();
    const built = try fixture.build(.{ .credentials = &builtin_credentials });
    const gateway = built.provider("cloudflare-ai-gateway").?;
    try testing.expectEqualStrings(
        "https://api.cloudflare.com/client/v4/accounts/acct/ai/v1/chat/completions",
        gateway.url,
    );
    try testing.expectEqualStrings("x-session-affinity", gateway.session_header.?);
    try testing.expectEqualStrings("secret", gateway.token.?);
    // Also for the Messages API, which would send the credential in x-api-key.
    try testing.expectEqualStrings("authorization", gateway.credential_header.?.name);
    try testing.expectEqualStrings("Bearer", gateway.credential_header.?.scheme.?);
    try testing.expectEqual(1, gateway.headers.len);
    try testing.expectEqualStrings("cf-aig-gateway-id", gateway.headers[0].name);
    try testing.expectEqualStrings("default", gateway.headers[0].value);

    // The same models as Workers AI, so a bare name needs its provider.
    const qwen = built.models[models.indexOf(built.models, "cloudflare-ai-gateway/qwen3.8-27b").?];
    try testing.expectEqualStrings("@cf/qwen/qwen3.8-27b", qwen.id);
    try testing.expectEqualStrings("", qwen.url);
    try testing.expectEqualStrings("xhigh", qwen.levels.get(.max).?);
    try testing.expectEqual(meter.Cost{ .input = 0.45, .output = 3.2, .cache_read = 0.05 }, qwen.cost.?);
    try testing.expectEqual(null, models.indexOf(built.models, "qwen3.8-27b"));
    for ([_][]const u8{ "deepseek-v4.1-flash-1214", "gpt-oss-120b" }) |name| {
        try testing.expectEqual(2, models.count(built.models, name));
    }

    try fixture.env.put("CLOUDFLARE_GATEWAY_ID", "mine");
    const named = try fixture.build(.{ .credentials = &builtin_credentials });
    try testing.expectEqualStrings("mine", named.provider("cloudflare-ai-gateway").?.headers[0].value);
}

test "only models that accept images see them" {
    var fixture: Fixture = undefined;
    try fixture.init(&builtin_env);
    defer fixture.deinit();
    const built = try fixture.build(.{ .credentials = &builtin_credentials });

    const seeing = [_][]const u8{
        "deepseek-v4.1-flash-1214", "gemma-4-26b-a4b-it", "llama-4-scout-17b-16e-instruct",
        "qwen3.8-27b",              "apertus-v1.5-8b",    "inkling-2-small",
        "claude-opus-5.5",          "claude-sonnet-5.5",  "gpt-6.1-sol",
    };
    try testing.expect(built.models.len > seeing.len);
    for (built.models) |model| {
        const image_input = for (seeing) |name| {
            if (std.mem.eql(u8, name, model.name)) break true;
        } else false;
        testing.expectEqual(image_input, model.images) catch |err| {
            std.debug.print("{s}/{s}\n", .{ model.provider, model.name });
            return err;
        };
    }
}

test "providers and models sort by name while allowing duplicate model names across providers" {
    var fixture: Fixture = undefined;
    try fixture.init(&.{.{ "LOCAL_KEY", "k" }});
    defer fixture.deinit();
    const built = try fixture.build(.{
        .providers = &.{
            .{
                .name = "local",
                .url = "http://localhost:8080/v1/chat/completions",
                .headers = &.{.{ .name = "x-key", .value = "key ${LOCAL_KEY}!" }},
                .models = &.{
                    .{
                        .name = "qwen",
                        .id = "qwen3",
                        .levels = .{ .high = "high" },
                        .max_output = 4096,
                    },
                    .{
                        .name = "kimi",
                        .id = "kimi-local",
                    },
                },
            },
            .{
                .name = "gateway",
                .url = "https://gateway.example/v1",
                .session_header = "x-s",
                .models = &.{.{ .name = "kimi", .id = "vendor/kimi" }},
            },
        },
        .credentials = &.{.{ .provider = "local", .token = "plain" }},
    });
    try testing.expectEqual(0, built.notices.len);

    try testing.expectEqual(3, built.models.len);
    try testing.expectEqualStrings("gateway", built.models[0].provider);
    try testing.expectEqualStrings("vendor/kimi", built.models[0].id);
    try testing.expectEqualStrings("kimi-local", built.models[1].id);
    try testing.expectEqualStrings("local", built.models[1].provider);
    const qwen = built.models[2];
    try testing.expectEqualStrings("qwen", qwen.name);
    try testing.expectEqual(4096, qwen.max_output);
    try testing.expectEqualStrings("high", qwen.levels.get(.high).?);
    try testing.expectEqual(null, qwen.levels.get(.low));

    try testing.expectEqual(2, built.providers.len);
    try testing.expectEqualStrings("gateway", built.providers[0].name);
    const local = built.provider("local").?;
    try testing.expectEqualStrings("http://localhost:8080/v1/chat/completions", local.url);
    try testing.expectEqualStrings("plain", local.token.?);
    try testing.expectEqual(null, local.session_header);
    try testing.expectEqualStrings("x-key", local.headers[0].name);
    try testing.expectEqualStrings("key k!", local.headers[0].value);
    // A provider without a token sends none.
    try testing.expectEqual(null, built.provider("gateway").?.token);
}

test "unavailable providers emit notices except for missing credentials while others stay usable" {
    var fixture: Fixture = undefined;
    try fixture.init(&.{});
    defer fixture.deinit();
    const providers = [_]ProviderEntry{
        .{
            .name = "broker",
            .url = "https://broker.example/v1",
            .models = &.{.{ .name = "small", .id = "s" }},
        },
        .{
            .name = "hosted",
            .url = "https://hosted.example/v1",
            .models = &.{.{ .name = "medium", .id = "m" }},
        },
        .{
            .name = "local",
            .url = "http://localhost/v1",
            .models = &.{.{ .name = "qwen", .id = "q" }},
        },
        .{
            .name = "far",
            .url = "https://${FAR_HOST}/v1",
            .models = &.{.{ .name = "big", .id = "b" }},
        },
    };
    const built = try fixture.build(.{ .providers = &providers, .credentials = &.{
        .{
            .provider = "hosted",
            .problem = "HOSTED_API_KEY is not set",
            .missing = true,
        },
        .{
            .provider = "broker",
            .problem = "its auth command failed",
        },
    } });
    try testing.expectEqual(1, built.providers.len);
    try testing.expectEqual(null, built.provider("local").?.token);
    try testing.expectEqual(null, built.provider("hosted"));
    try testing.expectEqual(null, built.whyNot("local"));
    try testing.expectEqualStrings("HOSTED_API_KEY is not set", built.whyNot("hosted").?);
    try testing.expectEqualStrings("FAR_HOST is not set", built.whyNot("far").?);
    try testing.expectEqual(2, built.notices.len);
    try testing.expectEqualStrings(
        "the provider broker is not available: its auth command failed",
        built.notices[0],
    );
    try testing.expectEqualStrings(
        "the provider far is not available: FAR_HOST is not set",
        built.notices[1],
    );
    // The models stay known.
    try testing.expect(models.indexOf(built.models, "hosted/medium") != null);
    try testing.expect(models.indexOf(built.models, "far/big") != null);
}

test "a provider with the name fake and a provider with a bad url are left out with a notice" {
    var fixture: Fixture = undefined;
    try fixture.init(&.{});
    defer fixture.deinit();
    const built = try fixture.build(.{ .providers = &.{
        .{
            .name = "fake",
            .url = "http://localhost/v1",
            .models = &.{.{ .name = "mine", .id = "m" }},
        },
        .{
            .name = "odd",
            .url = "://",
            .models = &.{.{ .name = "odd-one", .id = "o" }},
        },
    } });
    try testing.expectEqual(2, built.notices.len);
    try testing.expectEqualStrings(
        "the provider name fake is taken; choose another",
        built.notices[0],
    );
    try testing.expectEqualStrings(
        "the provider odd is not available: its url is not valid",
        built.notices[1],
    );
    try testing.expectEqual(null, models.indexOf(built.models, "mine"));
    try testing.expectEqual(0, built.providers.len);
}

test "expand replaces referenced env vars and leaves plain text unchanged" {
    var fixture: Fixture = undefined;
    try fixture.init(&.{ .{ "A", "1" }, .{ "EMPTY", "" } });
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    var missing: []const u8 = "";
    try testing.expectEqualStrings("plain", try expand(arena, "plain", &fixture.env, &missing));
    try testing.expectEqualStrings(
        "1-1/",
        try expand(arena, "${A}-${A}/${EMPTY}", &fixture.env, &missing),
    );
    try testing.expectEqualStrings("1 ${A", try expand(arena, "${A} ${A", &fixture.env, &missing));
    try testing.expectEqualStrings("$A {A}", try expand(arena, "$A {A}", &fixture.env, &missing));
    try testing.expectError(error.NotSet, expand(arena, "${A}${B}", &fixture.env, &missing));
    try testing.expectEqualStrings("B", missing);
}

test "a variable that is not set or empty gives its fallback" {
    var fixture: Fixture = undefined;
    try fixture.init(&.{ .{ "A", "1" }, .{ "EMPTY", "" } });
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    var missing: []const u8 = "";
    try testing.expectEqualStrings(
        "1/default/x",
        try expand(arena, "${A:-2}/${B:-default}/${EMPTY:-x}", &fixture.env, &missing),
    );
    try testing.expectEqualStrings("/", try expand(arena, "${B:-}/", &fixture.env, &missing));
}

test "model url resolves against provider url and model options override provider options" {
    var fixture: Fixture = undefined;
    try fixture.init(&.{.{ "ACCOUNT", "a1" }});
    defer fixture.deinit();
    const built = try fixture.build(.{ .providers = &.{.{
        .name = "gateway",
        .url = "https://gateway.example/v1/${ACCOUNT}/${GATEWAY:-default}/",
        .chat_completions = .{ .include_usage = true },
        .responses = .{ .store = true },
        .anthropic = .{ .threads = true },
        .models = &.{
            .{
                .name = "a",
                .id = "a",
                .url = "compat/v1/chat/completions",
                .chat_completions = .{ .include_usage = false },
            },
            .{
                .name = "anthropic",
                .id = "claude",
                .url = "anthropic/v1/messages",
                .shape = .anthropic_messages,
                .anthropic = .{ .threads = false },
            },
            .{
                .name = "b",
                .id = "b",
                .url = "https://other.example/${ACCOUNT}/chat",
                .responses = .{ .store = false },
            },
            .{
                .name = "c",
                .id = "c",
            },
        },
    }} });
    try testing.expectEqual(0, built.notices.len);
    try testing.expectEqualStrings(
        "https://gateway.example/v1/a1/default/",
        built.provider("gateway").?.url,
    );
    try testing.expectEqualStrings(
        "https://gateway.example/v1/a1/default/compat/v1/chat/completions",
        built.models[0].url,
    );
    try testing.expectEqual(false, built.models[0].chat_completions.include_usage.?);
    try testing.expectEqual(models.Shape.chat_completions, built.models[0].shape);
    try testing.expectEqual(models.Shape.anthropic_messages, built.models[1].shape);
    try testing.expectEqualStrings(
        "https://gateway.example/v1/a1/default/anthropic/v1/messages",
        built.models[1].url,
    );
    try testing.expectEqualStrings("https://other.example/a1/chat", built.models[2].url);
    try testing.expectEqual(true, built.models[2].chat_completions.include_usage.?);
    try testing.expectEqual(false, built.models[2].responses.store.?);
    try testing.expectEqual(true, built.models[3].responses.store.?);
    try testing.expectEqual(false, built.models[1].anthropic.threads.?);
    try testing.expectEqual(true, built.models[3].anthropic.threads.?);
    try testing.expectEqualStrings("", built.models[3].url);
}

test "a model url with a variable that is not set makes its provider unavailable" {
    var fixture: Fixture = undefined;
    try fixture.init(&.{});
    defer fixture.deinit();
    const built = try fixture.build(.{
        .providers = &.{
            .{
                .name = "unset",
                .url = "https://unset.example/",
                .models = &.{.{ .name = "u", .id = "u", .url = "${NOT_SET}/chat" }},
            },
        },
    });
    try testing.expectEqualStrings("NOT_SET is not set", built.whyNot("unset").?);
}

test "a provider's url, headers and model urls take its stored vars when the environment lacks them" {
    var fixture: Fixture = undefined;
    try fixture.init(&.{.{ "ORG", "from-env" }});
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    var vars: std.array_hash_map.String([]const u8) = .empty;
    try vars.put(arena, "ACCOUNT", "acct");
    try vars.put(arena, "ORG", "stored");
    try vars.put(arena, "ROUTE", "chat");
    const provider: ProviderEntry = .{
        .name = "stored",
        .url = "https://gw.example/${ACCOUNT}/v1/",
        .headers = &.{.{ .name = "x-org", .value = "${ORG}" }},
        .models = &.{.{ .name = "m", .id = "m", .url = "${ROUTE}/completions" }},
    };
    var other = provider;
    other.name = "other";
    const built = try fixture.build(.{
        .providers = &.{ provider, other },
        .credentials = &.{
            .{ .provider = "stored", .token = "secret", .vars = vars },
            .{ .provider = "other", .token = "secret" },
        },
    });

    const stored = built.provider("stored") orelse {
        std.debug.print("stored: {?s}\n", .{built.whyNot("stored")});
        return error.Unavailable;
    };
    try testing.expectEqualStrings("https://gw.example/acct/v1/", stored.url);
    try testing.expectEqualStrings("from-env", stored.headers[0].value);
    const model = built.models[models.indexOf(built.models, "stored/m").?];
    try testing.expectEqualStrings("https://gw.example/acct/v1/chat/completions", model.url);
    // The vars of one provider do not fill another's.
    try testing.expectEqualStrings("ACCOUNT is not set", built.whyNot("other").?);
}

test "invalid header or credential disables provider without leaking secret values" {
    var fixture: Fixture = undefined;
    try fixture.init(&.{.{ "EVIL", "sec\r\nx-injected: ret" }});
    defer fixture.deinit();
    const built = try fixture.build(.{
        .providers = &.{
            .{
                .name = "name",
                .url = "https://p.example/",
                .headers = &.{.{ .name = "x key", .value = "v" }},
            },
            .{
                .name = "value",
                .url = "https://p.example/",
                .headers = &.{.{ .name = "x-evil", .value = "${EVIL}" }},
            },
            .{
                .name = "catalog",
                .url = "https://p.example/",
                .catalog = .{
                    .url = "models",
                    .headers = &.{.{ .name = "x-list", .value = "a\x00b" }},
                },
            },
            .{
                .name = "session",
                .url = "https://p.example/",
                .session_header = "x-session:",
            },
            .{
                .name = "token",
                .url = "https://p.example/",
            },
            .{
                .name = "placement",
                .url = "https://p.example/",
                .credential_header = .{ .name = "" },
            },
            .{
                .name = "scheme",
                .url = "https://p.example/",
                .credential_header = .{ .name = "authorization", .scheme = "Bear er" },
            },
            .{
                .name = "fine",
                .url = "https://p.example/",
                .headers = &.{.{ .name = "x-tab", .value = "a\tb \xe2\x9c\x93" }},
                .credential_header = .{ .name = "x-key" },
            },
        },
        .credentials = &.{
            .{ .provider = "token", .token = "sec\nret" },
            .{ .provider = "placement", .token = "secret" },
            .{ .provider = "scheme", .token = "secret" },
            .{ .provider = "fine", .token = "secret" },
        },
    });
    try testing.expectEqualStrings("a header name is not valid", built.whyNot("name").?);
    try testing.expectEqualStrings("the value of its header x-evil is not valid", built.whyNot("value").?);
    try testing.expectEqualStrings("the value of its header x-list is not valid", built.whyNot("catalog").?);
    try testing.expectEqualStrings("a header name is not valid", built.whyNot("session").?);
    try testing.expectEqualStrings("its credential is not a valid header value", built.whyNot("token").?);
    try testing.expectEqualStrings("a header name is not valid", built.whyNot("placement").?);
    try testing.expectEqualStrings("the scheme of its credential header is not valid", built.whyNot("scheme").?);
    try testing.expectEqualStrings("x-key", built.provider("fine").?.credential_header.?.name);
    for (built.notices) |notice| {
        try testing.expect(std.mem.find(u8, notice, "sec") == null);
        try testing.expect(std.mem.find(u8, notice, "ret") == null);
    }
}

test "catalog model with unusable url is dropped with notice while provider stays usable" {
    var fixture: Fixture = undefined;
    try fixture.init(&.{});
    defer fixture.deinit();
    const built = try fixture.build(.{
        .providers = &.{.{ .name = "p", .url = "https://p.example/v1/", .models = &.{
            .{ .name = "given", .id = "g", .url = "chat" },
            .{ .name = "far", .id = "f", .url = "https://other.example/chat", .remote = true },
            .{ .name = "unset", .id = "u", .url = "${NOT_SET}/chat", .remote = true },
            .{ .name = "near", .id = "n", .url = "near/chat", .remote = true },
        } }},
        .credentials = &.{.{ .provider = "p", .token = "secret" }},
    });
    try testing.expect(built.provider("p") != null);
    try testing.expectEqual(2, built.models.len);
    try testing.expectEqualStrings("https://p.example/v1/chat", built.models[0].url);
    try testing.expectEqualStrings("https://p.example/v1/near/chat", built.models[1].url);
    try testing.expectEqual(2, built.notices.len);
    try testing.expectEqualStrings(
        "the model far of the catalog of p is left out: it is at another origin than its provider",
        built.notices[0],
    );
    try testing.expectEqualStrings(
        "the model unset of the catalog of p is left out: NOT_SET is not set",
        built.notices[1],
    );
}

test "a model of a catalog stays marked as one" {
    var fixture: Fixture = undefined;
    try fixture.init(&.{});
    defer fixture.deinit();
    const built = try fixture.build(
        .{
            .providers = &.{
                .{
                    .name = "p",
                    .url = "https://p.example/",
                    .models = &.{
                        .{ .name = "a", .id = "a", .remote = true },
                        .{ .name = "b", .id = "b" },
                    },
                },
            },
        },
    );
    try testing.expect(built.models[0].remote);
    try testing.expect(!built.models[1].remote);
}

test "catalog url resolves against provider and sends credentials only to same origin or when asked" {
    var fixture: Fixture = undefined;
    try fixture.init(&.{.{ "ORG", "o1" }});
    defer fixture.deinit();
    const headers = [_]Header{.{ .name = "x-org", .value = "${ORG}" }};
    const list = [_]Header{.{ .name = "x-list", .value = "all" }};
    const built = try fixture.build(.{
        .providers = &.{
            .{
                .name = "same",
                .url = "https://gw.example/v1/chat/completions",
                .headers = &headers,
                .catalog = .{ .url = "../models", .headers = &list, .parse = 7 },
            },
            .{
                .name = "custom",
                .url = "https://gw.example:443/v1/",
                .credential_header = .{ .name = "x-key" },
                .catalog = .{ .url = "https://GW.example/v1/models" },
            },
            .{
                .name = "explicit",
                .url = "https://gw.example/v1/",
                .headers = &.{.{ .name = "Authorization", .value = "Basic abc" }},
                .catalog = .{ .url = "models" },
            },
            .{
                .name = "other",
                .url = "https://gw.example/v1/",
                .headers = &headers,
                .catalog = .{ .url = "https://list.example/${ORG}.json", .headers = &list },
            },
            .{
                .name = "port",
                .url = "https://gw.example/v1/",
                .catalog = .{ .url = "https://gw.example:8443/models" },
            },
            .{
                .name = "trusted",
                .url = "https://gw.example/v1/",
                .headers = &headers,
                .credential_header = .{ .name = "x-key" },
                .catalog = .{ .url = "https://list.example/models", .credential = true },
            },
            .{
                .name = "anthropic",
                .url = "https://gw.example/v1/messages",
                .shape = .anthropic_messages,
                .catalog = .{ .url = "models" },
            },
            .{
                .name = "plain",
                .url = "https://gw.example/v1/",
            },
        },
        .credentials = &.{
            .{ .provider = "same", .token = "secret" },
            .{ .provider = "custom", .token = "secret" },
            .{ .provider = "explicit", .token = "secret" },
            .{ .provider = "other", .token = "secret" },
            .{ .provider = "port", .token = "secret" },
            .{ .provider = "trusted", .token = "secret" },
            .{ .provider = "anthropic", .token = "secret" },
        },
    });

    const same = built.provider("same").?.catalog.?;
    try testing.expectEqualStrings("https://gw.example/v1/models", same.url);
    try testing.expectEqualStrings("authorization", same.credential.?.name);
    try testing.expectEqualStrings("Bearer secret", same.credential.?.value);
    try testing.expectEqual(2, same.headers.len);
    try testing.expectEqualStrings("o1", same.headers[0].value);
    try testing.expectEqualStrings("x-list", same.headers[1].name);
    try testing.expectEqual(7, same.parse.?);

    const custom = built.provider("custom").?.catalog.?;
    try testing.expectEqualStrings("x-key", custom.credential.?.name);
    try testing.expectEqualStrings("secret", custom.credential.?.value);

    const explicit = built.provider("explicit").?.catalog.?;
    try testing.expectEqual(null, explicit.credential);
    try testing.expectEqualStrings("Basic abc", explicit.headers[0].value);

    const other = built.provider("other").?.catalog.?;
    try testing.expectEqualStrings("https://list.example/o1.json", other.url);
    try testing.expectEqual(null, other.credential);
    try testing.expectEqual(1, other.headers.len);
    try testing.expectEqualStrings("x-list", other.headers[0].name);

    try testing.expectEqual(null, built.provider("port").?.catalog.?.credential);

    const trusted = built.provider("trusted").?.catalog.?;
    try testing.expectEqualStrings("x-key", trusted.credential.?.name);
    try testing.expectEqualStrings("secret", trusted.credential.?.value);
    try testing.expectEqual(0, trusted.headers.len);

    const anthropic = built.provider("anthropic").?.catalog.?;
    try testing.expectEqualStrings("x-api-key", anthropic.credential.?.name);
    try testing.expectEqualStrings("secret", anthropic.credential.?.value);

    try testing.expectEqual(null, built.provider("plain").?.catalog);
}

test "pending credential keeps provider usable, guards catalog URLs, and records catalog credential header" {
    var fixture: Fixture = undefined;
    try fixture.init(&.{});
    defer fixture.deinit();
    const list = [_]Header{.{ .name = "x-list", .value = "all" }};
    const explicit_auth = [_]Header{.{ .name = "Authorization", .value = "Basic abc" }};
    const remote_models = [_]Model{
        .{ .name = "ok", .id = "ok", .url = "https://gw.example/v1/chat", .remote = true },
        .{ .name = "far", .id = "far", .url = "https://other.example/v1/chat", .remote = true },
    };
    const built = try fixture.build(.{
        .providers = &.{
            .{
                .name = "same",
                .url = "https://gw.example/v1/chat",
                .models = &remote_models,
                .catalog = .{ .url = "models", .headers = &list },
            },
            .{
                .name = "other",
                .url = "https://gw.example/v1/chat",
                .catalog = .{ .url = "https://list.example/models" },
            },
            .{
                .name = "trusted",
                .url = "https://gw.example/v1/chat",
                .credential_header = .{ .name = "x-key" },
                .catalog = .{ .url = "https://list.example/models", .credential = true },
            },
            .{
                .name = "explicit",
                .url = "https://gw.example/v1/chat",
                .catalog = .{ .url = "models", .headers = &explicit_auth },
            },
        },
        .credentials = &.{
            .{ .provider = "same", .pending = true },
            .{ .provider = "other", .pending = true },
            .{ .provider = "trusted", .pending = true },
            .{ .provider = "explicit", .pending = true },
        },
    });

    const same = built.provider("same").?;
    try testing.expectEqual(null, same.token);
    try testing.expectEqual(null, same.catalog.?.credential);
    try testing.expectEqualStrings("authorization", same.catalog.?.credential_header.?.name);
    try testing.expectEqualStrings("Bearer", same.catalog.?.credential_header.?.scheme.?);
    try testing.expectEqual(1, built.models.len);
    try testing.expectEqualStrings("ok", built.models[0].name);
    try testing.expectEqual(1, built.notices.len);
    try testing.expectEqualStrings(
        "the model far of the catalog of same is left out: it is at another origin than its provider",
        built.notices[0],
    );

    const other = built.provider("other").?.catalog.?;
    try testing.expectEqual(null, other.credential);
    try testing.expectEqual(null, other.credential_header);

    const trusted = built.provider("trusted").?.catalog.?;
    try testing.expectEqual(null, trusted.credential);
    try testing.expectEqualStrings("x-key", trusted.credential_header.?.name);
    try testing.expectEqual(null, trusted.credential_header.?.scheme);

    const explicit = built.provider("explicit").?.catalog.?;
    try testing.expectEqual(null, explicit.credential);
    try testing.expectEqual(null, explicit.credential_header);
}

test "built-in providers set explicit cache ttl and resolved catalog urls" {
    var fixture: Fixture = undefined;
    try fixture.init(&builtin_env);
    defer fixture.deinit();
    const credentials = builtin_credentials ++ [_]Credential{
        .{ .provider = "anthropic", .token = "k" },
        .{ .provider = "openai", .token = "k" },
        .{ .provider = "google", .token = "k" },
    };
    const built = try fixture.build(.{ .credentials = &credentials });
    try testing.expectEqual(0, built.notices.len);

    const expected = [_]struct {
        name: []const u8,
        shape: models.Shape,
        cache_ttl: u32,
        catalog: []const u8,
        models: usize,
    }{
        .{
            .name = "anthropic",
            .shape = .anthropic_messages,
            .cache_ttl = 300,
            .catalog = "https://api.anthropic.com/v1/models?limit=1000",
            .models = 0,
        },
        .{
            .name = "openai",
            .shape = .openai_responses,
            .cache_ttl = 300,
            .catalog = "https://api.openai.com/v1/models",
            .models = 3,
        },
        .{
            .name = "google",
            .shape = .gemini,
            .cache_ttl = 1200,
            .catalog = "https://generativelanguage.googleapis.com/v1beta/models/?pageSize=1000",
            .models = 2,
        },
    };
    for (expected) |want| {
        const entry = for (builtin_providers) |entry| {
            if (std.mem.eql(u8, entry.name, want.name)) break entry;
        } else unreachable;
        try testing.expectEqual(want.shape, entry.shape);
        try testing.expectEqual(@as(?u32, want.cache_ttl), entry.cache_ttl);
        try testing.expectEqual(want.models, entry.models.len);
        const provider = built.provider(want.name).?;
        try testing.expectEqualStrings(want.catalog, provider.catalog.?.url);
        try testing.expectEqualStrings("k", provider.token.?);
    }
    const anthropic = built.provider("anthropic").?.catalog.?;
    try testing.expectEqualStrings("anthropic-version", anthropic.headers[0].name);
    try testing.expectEqualStrings("2026-10-21", anthropic.headers[0].value);
    try testing.expectEqualStrings("x-api-key", anthropic.credential.?.name);
    try testing.expectEqualStrings("k", anthropic.credential.?.value);
    try testing.expectEqualStrings("x-goog-api-key", built.provider("google").?.catalog.?.credential.?.name);
    try testing.expectEqualStrings(
        "authorization",
        built.provider("openai").?.catalog.?.credential.?.name,
    );

    try testing.expectEqual(null, built.provider("workers-ai").?.catalog);
    try testing.expectEqual(null, built.provider("cloudflare-ai-gateway").?.catalog);
    try testing.expectEqual(
        @as(?u32, 300),
        built.models[models.indexOf(built.models, "workers-ai/deepseek-v4.1-flash-1214").?].cache_ttl,
    );
    try testing.expectEqual(
        @as(?u32, 300),
        built.models[models.indexOf(built.models, "cloudflare-ai-gateway/qwen3.8-27b").?].cache_ttl,
    );
}

test "a model of the google catalog resolves to its streaming endpoint" {
    var fixture: Fixture = undefined;
    try fixture.init(&.{});
    defer fixture.deinit();
    var google = for (builtin_providers) |entry| {
        if (std.mem.eql(u8, entry.name, "google")) break entry;
    } else unreachable;
    google.models = &.{.{ .name = "g", .id = "g", .url = "./g:streamGenerateContent?alt=sse" }};
    const built = try fixture.build(.{
        .providers = &.{google},
        .credentials = &.{.{ .provider = "google", .token = "k" }},
    });
    try testing.expectEqual(0, built.notices.len);
    try testing.expectEqualStrings(
        "https://generativelanguage.googleapis.com/v1beta/models/g:streamGenerateContent?alt=sse",
        built.models[0].url,
    );
    try testing.expectEqualStrings(
        "https://generativelanguage.googleapis.com/v1beta/models/?pageSize=1000",
        built.provider("google").?.catalog.?.url,
    );
}

test "a model without max_output takes the default and an explicit one wins" {
    var fixture: Fixture = undefined;
    try fixture.init(&.{});
    defer fixture.deinit();
    const built = try fixture.build(.{ .providers = &.{.{
        .name = "local",
        .url = "http://localhost/v1",
        .models = &.{
            .{ .name = "plain", .id = "plain" },
            .{ .name = "explicit", .id = "explicit", .max_output = 16_384 },
        },
    }} });
    try testing.expectEqual(0, built.notices.len);
    try testing.expectEqual(default_max_output, built.models[0].max_output);
    try testing.expectEqual(16_384, built.models[1].max_output);
}

test "the global catalog request expands its url and headers without a credential" {
    var fixture: Fixture = undefined;
    try fixture.init(&.{.{ "BASE", "https://list.example" }});
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    const request = try buildGlobalCatalog(arena, .{
        .url = "${BASE}/api.json",
        .headers = &.{.{ .name = "x-list", .value = "all" }},
    }, &fixture.env);
    try testing.expectEqualStrings("https://list.example/api.json", request.url);
    try testing.expectEqualStrings("x-list", request.headers[0].name);
    try testing.expectEqualStrings("all", request.headers[0].value);
    try testing.expectEqual(null, request.credential);
    try testing.expectEqual(null, request.credential_header);
    try testing.expectEqual(null, request.parse);
    try testing.expectEqualStrings("https://models.dev/api.json", default_models_catalog.url);
    const unset: Catalog = .{ .url = "${MISSING}/api.json" };
    try testing.expectError(error.NotSet, buildGlobalCatalog(arena, unset, &fixture.env));
    try testing.expectError(
        error.BadUrl,
        buildGlobalCatalog(arena, .{ .url = "ftp://list.example/api.json" }, &fixture.env),
    );
    try testing.expectEqualStrings(
        "ws://127.0.0.1:8080/v1/responses",
        try providerUrl("ws://127.0.0.1:8080/v1/responses"),
    );
    try testing.expectEqualStrings(
        "wss://api.example.com/v1/responses",
        try providerUrl("wss://api.example.com/v1/responses"),
    );
    try testing.expectError(error.BadUrl, providerUrl("ftp://api.example.com/v1"));
    try testing.expectError(error.BadUrl, httpUrl("wss://api.example.com/v1"));
}

test "built-in openai transcription models resolve audio/transcriptions and zero max_output" {
    var fixture: Fixture = undefined;
    try fixture.init(&.{});
    defer fixture.deinit();
    const built = try fixture.build(.{
        .credentials = &.{.{ .provider = "openai", .token = "sk-test" }},
    });
    for ([_][]const u8{ "openai/gpt-4o-transcribe", "openai/gpt-4o-mini-transcribe", "openai/whisper-1" }) |name| {
        const idx = models.indexOf(built.models, name).?;
        const entry = built.models[idx];
        try testing.expectEqual(models.Shape.openai_transcriptions, entry.shape);
        try testing.expectEqual(models.Shape.Kind.transcription, entry.shape.kind());
        try testing.expectEqual(@as(u32, 0), entry.max_output);
        try testing.expectEqualStrings("https://api.openai.com/v1/audio/transcriptions", entry.url);
    }
}
