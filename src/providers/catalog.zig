//! Remote model catalogs fetched from providers and cached locally on disk.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const http_client = @import("../net/http.zig");
const meter = @import("../protocol/meter.zig");
const config = @import("config.zig");
const models = @import("models.zig");

/// The largest body that jig takes.
pub const max_bytes = 16 * 1024 * 1024;

/// The most models that jig takes from one catalog.
pub const max_models = 4096;

/// Where the copy of the catalog of `provider` is kept.
pub fn cachePath(
    arena: Allocator,
    env: *const std.process.Environ.Map,
    provider: []const u8,
) error{ OutOfMemory, NoHome }![]const u8 {
    const name = try arena.print("{s}.json", .{provider});
    if (env.get("XDG_CACHE_HOME")) |home| if (home.len > 0) {
        return Io.Dir.path.join(arena, &.{ home, "jig", "catalogs", name });
    };
    const home = env.get("HOME") orelse return error.NoHome;
    return Io.Dir.path.join(arena, &.{ home, ".cache", "jig", "catalogs", name });
}

pub const Cached = struct {
    body: []const u8,
    /// ETag returned by the server for this catalog response.
    etag: ?[]const u8 = null,
};

/// The copy at `path`. Null when there is none or it cannot be read.
pub fn load(arena: Allocator, io: Io, path: []const u8) error{OutOfMemory}!?Cached {
    const cwd = Io.Dir.cwd();
    const body = cwd.readFileAlloc(io, path, arena, .limited(max_bytes)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    const etag_path = try etagPath(arena, path);
    const etag = cwd.readFileAlloc(io, etag_path, arena, .limited(1024)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => null,
    };
    return .{ .body = body, .etag = etag };
}

/// Keeps `cached` at `path`. A reader gets the old copy or the new one.
pub fn save(arena: Allocator, io: Io, path: []const u8, cached: Cached) !void {
    const cwd = Io.Dir.cwd();
    _ = try cwd.createDirPathStatus(io, Io.Dir.path.dirname(path) orelse ".", .default_dir);
    try writeAtomic(io, path, cached.body);
    // An old tag with a new body only costs one more download.
    const etag_path = try etagPath(arena, path);
    if (cached.etag) |etag| try writeAtomic(
        io,
        etag_path,
        etag,
    ) else cwd.deleteFile(io, etag_path) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
}

fn writeAtomic(io: Io, path: []const u8, bytes: []const u8) !void {
    var file = try Io.Dir.cwd().createFileAtomic(io, path, .{ .replace = true });
    defer file.deinit(io);
    try file.file.writeStreamingAll(io, bytes);
    try file.replace(io);
}

fn etagPath(arena: Allocator, path: []const u8) error{OutOfMemory}![]const u8 {
    const stem = path[0 .. path.len - Io.Dir.path.extension(path).len];
    return arena.print("{s}.etag", .{stem});
}

/// Receives how much of the body arrived, in whole percents, each time that
/// number grows. Only for a body whose length the server sent.
pub const Progress = struct {
    ctx: *anyopaque,
    report: *const fn (ctx: *anyopaque, percent: u8) void,
};

pub const Fetched = union(enum) {
    /// The copy with the tag that was sent is current.
    not_modified,
    new: Cached,
};

pub const FetchError = error{ Failed, OutOfMemory, Canceled };

/// Asks for the catalog, with `etag` as the tag of the copy that jig has.
/// The body lives in `arena`. With `error.Failed`, `reason` describes the failure.
pub fn fetch(
    client: *http_client.Client,
    arena: Allocator,
    io: Io,
    request: config.Provider.CatalogRequest,
    etag: ?[]const u8,
    progress: ?Progress,
    timeout: Io.Duration,
    reason: *[]const u8,
) FetchError!Fetched {
    const Done = union(enum) {
        reply: FetchError!Fetched,
        timeout: Io.Cancelable!void,
    };
    var buffer: [2]Done = undefined;
    var select: Io.Select(Done) = .init(io, &buffer);
    defer select.cancelDiscard();
    select.concurrent(
        .timeout,
        Io.sleep,
        .{ io, timeout, .awake },
    ) catch |err| return fail(arena, reason, "{t}", .{err});
    select.concurrent(
        .reply,
        receive,
        .{ client, arena, request, etag, progress, reason },
    ) catch |err| return fail(arena, reason, "{t}", .{err});
    return switch (try select.await()) {
        .reply => |result| result,
        .timeout => {
            select.cancelDiscard();
            return fail(arena, reason, "no answer within {f}", .{timeout});
        },
    };
}

fn fail(
    arena: Allocator,
    reason: *[]const u8,
    comptime format: []const u8,
    args: anytype,
) FetchError {
    reason.* = try arena.print(format, args);
    return error.Failed;
}

fn receive(
    client: *http_client.Client,
    arena: Allocator,
    request: config.Provider.CatalogRequest,
    etag: ?[]const u8,
    progress: ?Progress,
    reason: *[]const u8,
) FetchError!Fetched {
    const uri = std.Uri.parse(request.url) catch return fail(arena, reason, "its url is not valid", .{});
    var headers: std.ArrayList(std.http.Header) = .empty;
    for (request.headers) |header| try headers.append(arena, .{ .name = header.name, .value = header.value });
    if (request.credential) |header| try headers.append(arena, .{ .name = header.name, .value = header.value });
    if (etag) |tag| try headers.append(arena, .{ .name = "if-none-match", .value = tag });

    var req = client.request(.GET, uri, .{
        .extra_headers = headers.items,
    }) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => return fail(arena, reason, "{t}", .{err}),
    };
    defer req.deinit();
    req.sendBodiless() catch |err| {
        const cause = req.connection.?.cause(err);
        if (cause == error.Canceled) return error.Canceled;
        return fail(arena, reason, "{t}", .{cause});
    };
    var response = req.receiveHead() catch |err| {
        const cause = req.connection.?.cause(err);
        if (cause == error.Canceled) return error.Canceled;
        return fail(arena, reason, "{t}", .{cause});
    };
    const status = response.head.status;
    if (status == .not_modified) {
        if (etag == null) return fail(arena, reason, "HTTP 304 without a copy", .{});
        return .not_modified;
    }
    if (status.class() != .success) return fail(arena, reason, "HTTP {d}", .{@backingInt(status)});

    var new_etag: ?[]const u8 = null;
    var it = response.head.iterateHeaders();
    while (it.next()) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, "etag")) new_etag = try arena.dupe(u8, header.value);
    }
    const length = response.head.content_length;
    if (length) |known| if (known > max_bytes) return fail(arena, reason, "it is larger than {d} bytes", .{max_bytes});

    var transfer: [16 * 1024]u8 = undefined;
    const reader = response.reader(&transfer);
    var body: std.ArrayList(u8) = .empty;
    var shown: u8 = 0;
    var chunk: [16 * 1024]u8 = undefined;
    while (true) {
        const got = reader.readSliceShort(&chunk) catch {
            const cause: anyerror = response.bodyErr() orelse req.connection.?.cause(error.ReadFailed);
            if (cause == error.Canceled) return error.Canceled;
            return fail(arena, reason, "{t}", .{cause});
        };
        if (got == 0) break;
        if (body.items.len + got > max_bytes) return fail(arena, reason, "it is larger than {d} bytes", .{max_bytes});
        try body.appendSlice(arena, chunk[0..got]);
        if (progress) |listener| if (length) |total| if (total > 0) {
            const percent: u8 = @intCast(@min(100, body.items.len * 100 / total));
            if (percent > shown) {
                shown = percent;
                listener.report(listener.ctx, percent);
            }
        };
        if (got < chunk.len) break;
    }
    return .{ .new = .{ .body = body.items, .etag = new_etag } };
}

/// The models of a body in the OpenAI form, `{"data":[{"id":...}]}`, each
/// with its id as its name. Reads the limits and prices that some servers add.
/// With `error.Invalid`, `reason` describes the problem.
pub fn parseOpenAi(
    arena: Allocator,
    body: []const u8,
    reason: *[]const u8,
) error{ Invalid, OutOfMemory }![]const config.Model {
    const Pricing = struct {
        prompt: ?[]const u8 = null,
        completion: ?[]const u8 = null,
        input_cache_read: ?[]const u8 = null,
        input_cache_write: ?[]const u8 = null,
    };
    const Item = struct {
        id: []const u8,
        context_length: ?u32 = null,
        max_input_tokens: ?u32 = null,
        max_tokens: ?u32 = null,
        top_provider: ?struct { max_completion_tokens: ?u32 = null } = null,
        pricing: ?Pricing = null,
    };
    const Form = struct { data: []const Item };
    const form = std.json.parseFromSliceLeaky(
        Form,
        arena,
        body,
        .{ .ignore_unknown_fields = true, .allocate = .alloc_always },
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            reason.* = "it is not a list of models in the OpenAI form";
            return error.Invalid;
        },
    };
    const list = try arena.alloc(config.Model, form.data.len);
    for (list, form.data) |*model, entry| model.* = .{
        .name = entry.id,
        .id = entry.id,
        .context_window = positive(entry.context_length) orelse positive(entry.max_input_tokens) orelse 0,
        .max_output = positive(entry.max_tokens) orelse
            if (entry.top_provider) |top| positive(top.max_completion_tokens) else null,
        .cost = if (entry.pricing) |pricing| openAiCost(pricing) else null,
    };
    return list;
}

fn positive(value: ?u32) ?u32 {
    const count = value orelse return null;
    return if (count > 0) count else null;
}

/// Prices in USD per million tokens of a per-token price, which is what
/// OpenRouter sends. Null when no field is a finite non-negative number.
fn openAiCost(pricing: anytype) ?meter.Cost {
    const input = perMillion(pricing.prompt);
    const output = perMillion(pricing.completion);
    const cache_read = perMillion(pricing.input_cache_read);
    const cache_write = perMillion(pricing.input_cache_write);
    if (input == null and output == null and cache_read == null and cache_write == null) return null;
    return .{
        .input = input orelse 0,
        .output = output orelse 0,
        .cache_read = cache_read orelse 0,
        .cache_write = cache_write orelse 0,
    };
}

fn perMillion(text: ?[]const u8) ?f64 {
    const given = text orelse return null;
    const price = std.fmt.parseFloat(f64, given) catch return null;
    if (!std.math.isFinite(price) or price < 0) return null;
    const scaled = price * 1_000_000.0;
    if (!std.math.isFinite(scaled)) return null;
    return scaled;
}

/// The models of a body in the Gemini form, `{"models":[{"name":...}]}`.
/// Keeps the models that generate content, each with a url relative to the
/// provider url. With `error.Invalid`, `reason` describes the problem.
pub fn parseGemini(
    arena: Allocator,
    body: []const u8,
    reason: *[]const u8,
) error{ Invalid, OutOfMemory }![]const config.Model {
    const Item = struct {
        name: []const u8,
        inputTokenLimit: ?u32 = null,
        outputTokenLimit: ?u32 = null,
        supportedGenerationMethods: ?[]const []const u8 = null,
    };
    const Form = struct { models: []const Item };
    const form = std.json.parseFromSliceLeaky(
        Form,
        arena,
        body,
        .{ .ignore_unknown_fields = true, .allocate = .alloc_always },
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            reason.* = "it is not a list of models in the Gemini form";
            return error.Invalid;
        },
    };
    var list: std.ArrayList(config.Model) = .empty;
    for (form.models) |entry| {
        const methods = entry.supportedGenerationMethods orelse continue;
        if (!contains(methods, "generateContent")) continue;
        const id = if (std.mem.startsWith(u8, entry.name, "models/")) entry.name[7..] else entry.name;
        if (id.len == 0) continue;
        try list.append(arena, .{
            .name = id,
            .id = id,
            .url = try arena.print("./{s}:streamGenerateContent?alt=sse", .{id}),
            .context_window = entry.inputTokenLimit orelse 0,
            .max_output = positive(entry.outputTokenLimit),
        });
    }
    return list.items;
}

fn contains(list: []const []const u8, wanted: []const u8) bool {
    for (list) |item| if (std.mem.eql(u8, item, wanted)) return true;
    return false;
}

/// Metadata of one model of a global catalog.
pub const ModelMeta = struct {
    provider: []const u8,
    id: []const u8,
    context_window: u32 = 0,
    max_output: ?u32 = null,
    cost: ?meter.Cost = null,
    images: bool = false,
    reasoning: bool = false,
    reasoning_toggle: bool = false,
    levels: config.Levels = .{},
    cache_ttl: ?u32 = null,
    non_text_output: bool = false,
};

/// Metadata for models, by provider and model id.
pub const Metadata = struct {
    entries: []const ModelMeta = &.{},
};

/// The models of a body in the models.dev form, `{ "<provider>": { "models":
/// { "<id>": ... } } }`. The raw document lives in a scratch arena that is
/// freed before the return. With `error.Invalid`, `reason` describes the problem.
pub fn parseModelsDev(
    gpa: Allocator,
    arena: Allocator,
    body: []const u8,
    reason: *[]const u8,
) error{ Invalid, OutOfMemory }!Metadata {
    const Limits = struct { context: ?u32 = null, output: ?u32 = null };
    const Costs = struct { input: ?f64 = null, output: ?f64 = null, cache_read: ?f64 = null, cache_write: ?f64 = null };
    const Modalities = struct { input: ?[]const []const u8 = null, output: ?[]const []const u8 = null };
    const ReasoningOption = struct { type: ?[]const u8 = null, values: ?[]const []const u8 = null };
    const Item = struct {
        limit: ?Limits = null,
        cost: ?Costs = null,
        modalities: ?Modalities = null,
        reasoning: ?bool = null,
        reasoning_options: ?[]const ReasoningOption = null,
    };
    const Form = std.json.ArrayHashMap(struct { models: ?std.json.ArrayHashMap(Item) = null });
    var scratch_state: std.heap.ArenaAllocator = .init(gpa);
    defer scratch_state.deinit();
    const form = std.json.parseFromSliceLeaky(
        Form,
        scratch_state.allocator(),
        body,
        .{ .ignore_unknown_fields = true, .allocate = .alloc_always },
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            reason.* = "it is not a list of models in the models.dev form";
            return error.Invalid;
        },
    };
    var entries: std.ArrayList(ModelMeta) = .empty;
    for (form.map.keys(), form.map.values()) |provider, source| {
        const listed = source.models orelse continue;
        for (listed.map.keys(), listed.map.values()) |id, item| {
            var meta: ModelMeta = .{
                .provider = try arena.dupe(u8, provider),
                .id = try arena.dupe(u8, id),
            };
            if (item.limit) |limit| {
                meta.context_window = limit.context orelse 0;
                meta.max_output = positive(limit.output);
            }
            if (item.cost) |cost| meta.cost = devCost(cost);
            if (item.modalities) |modalities| {
                meta.images = contains(modalities.input orelse &.{}, "image");
                const output = modalities.output orelse &.{};
                meta.non_text_output = output.len > 0 and !contains(output, "text");
            }
            meta.reasoning = item.reasoning orelse false;
            if (item.reasoning_options) |options| applyReasoningOptions(options, &meta);
            try entries.append(arena, meta);
        }
    }
    return .{ .entries = entries.items };
}

fn applyReasoningOptions(options: anytype, meta: *ModelMeta) void {
    for (options) |option| {
        const kind = option.type orelse continue;
        if (std.mem.eql(u8, kind, "toggle")) {
            meta.reasoning_toggle = true;
            continue;
        }
        if (!std.mem.eql(u8, kind, "effort")) continue;
        const values = option.values orelse continue;
        if (contains(values, "none")) meta.levels.off = "none";
        if (contains(values, "low")) {
            meta.levels.low = "low";
        } else if (contains(values, "minimal")) {
            meta.levels.low = "minimal";
        }
        if (contains(values, "medium")) meta.levels.medium = "medium";
        if (contains(values, "high")) meta.levels.high = "high";
        if (contains(values, "max")) {
            meta.levels.max = "max";
        } else if (contains(values, "xhigh")) {
            meta.levels.max = "xhigh";
        }
    }
}

fn devCost(costs: anytype) ?meter.Cost {
    const input = finite(costs.input);
    const output = finite(costs.output);
    if (input == null and output == null) return null;
    return .{
        .input = input orelse 0,
        .output = output orelse 0,
        .cache_read = finite(costs.cache_read) orelse 0,
        .cache_write = finite(costs.cache_write) orelse 0,
    };
}

fn finite(value: ?f64) ?f64 {
    const given = value orelse return null;
    return if (std.math.isFinite(given) and given >= 0) given else null;
}

/// The metadata of models that a custom catalog parse function made. A name
/// with a `/` is `provider/id`; any other name takes its id.
pub fn metadataFromModels(arena: Allocator, list: []const config.Model) error{OutOfMemory}!Metadata {
    const entries = try arena.alloc(ModelMeta, list.len);
    for (entries, list) |*meta, model| {
        const split = std.mem.findScalar(u8, model.name, '/');
        meta.* = .{
            .provider = if (split) |at| model.name[0..at] else "",
            .id = if (split) |at| model.name[at + 1 ..] else if (model.id.len > 0) model.id else model.name,
            .context_window = model.context_window,
            .max_output = model.max_output,
            .cost = model.cost,
            .images = model.images,
            .reasoning = !levelsEmpty(model.levels),
            .levels = model.levels,
            .cache_ttl = model.cache_ttl,
        };
    }
    return .{ .entries = entries };
}

/// `list` with each unset field of a model filled from `meta`. A remote model
/// that the metadata calls non-text is left out. Without metadata, `list`.
pub fn enrich(
    arena: Allocator,
    provider_name: []const u8,
    provider_shape: models.Shape,
    list: []const config.Model,
    meta: Metadata,
) error{OutOfMemory}![]const config.Model {
    if (meta.entries.len == 0) return list;
    var out: std.ArrayList(config.Model) = .empty;
    try out.ensureTotalCapacity(arena, list.len);
    for (list) |model| {
        const shape = model.shape orelse provider_shape;
        if (shape.kind() != .chat) {
            try out.append(arena, model);
            continue;
        }
        const matched = findMeta(meta, provider_name, model.id) orelse {
            try out.append(arena, model);
            continue;
        };
        if (model.remote and matched.non_text_output) continue;
        try out.append(arena, try mergeMeta(arena, model, matched, shape));
    }
    return out.items;
}

fn mergeMeta(
    arena: Allocator,
    model: config.Model,
    matched: *const ModelMeta,
    shape: models.Shape,
) error{OutOfMemory}!config.Model {
    var out = model;
    if (out.cost == null) out.cost = matched.cost;
    if (out.context_window == 0) out.context_window = matched.context_window;
    if (out.max_output == null) out.max_output = matched.max_output;
    if (!out.images) out.images = matched.images;
    if (out.cache_ttl == null) out.cache_ttl = matched.cache_ttl;
    if (levelsEmpty(out.levels)) {
        out.levels = if (!levelsEmpty(matched.levels))
            try dupeLevels(arena, matched.levels)
        else if (matched.reasoning)
            defaultLevels(shape)
        else
            .{};
        if (shape == .anthropic_messages and matched.reasoning_toggle and out.levels.off == null) {
            out.levels.off = "disabled";
        }
    }
    return out;
}

fn dupeLevels(arena: Allocator, levels: config.Levels) error{OutOfMemory}!config.Levels {
    var out: config.Levels = .{};
    inline for (comptime @typeInfo(config.Levels).@"struct".field_names) |name| {
        if (@field(levels, name)) |value| {
            @field(out, name) = try arena.dupe(u8, value);
        }
    }
    return out;
}

fn defaultLevels(shape: models.Shape) config.Levels {
    return switch (shape) {
        .anthropic_messages => .{ .low = "low", .medium = "medium", .high = "high", .max = "max" },
        .openai_responses => .{ .low = "low", .medium = "medium", .high = "high", .max = "xhigh" },
        .gemini => .{ .low = "low", .medium = "medium", .high = "high" },
        .chat_completions,
        .openai_transcriptions,
        .deepgram_listen,
        .system_one,
        .gemini_decisions,
        => .{},
    };
}

fn levelsEmpty(levels: config.Levels) bool {
    inline for (comptime @typeInfo(config.Levels).@"struct".field_names) |name| {
        if (@field(levels, name) != null) return false;
    }
    return true;
}

const Hint = struct { provider: []const u8, bare: []const u8 };

fn hintOf(model_id: []const u8) Hint {
    const last = std.mem.findScalarLast(u8, model_id, '/') orelse
        return .{ .provider = "", .bare = model_id };
    const first = std.mem.findScalar(u8, model_id, '/') orelse last;
    return .{
        .provider = if (model_id[0] == '@') "" else model_id[0..first],
        .bare = model_id[last + 1 ..],
    };
}

fn sameProvider(candidate: []const u8, provider_name: []const u8, hint: Hint) bool {
    if (std.mem.eql(u8, candidate, provider_name)) return true;
    return hint.provider.len > 0 and std.mem.eql(u8, candidate, hint.provider);
}

fn exactId(entry: *const ModelMeta, model_id: []const u8, bare: []const u8) bool {
    return std.mem.eql(u8, entry.id, model_id) or std.mem.eql(u8, entry.id, bare);
}

/// Whether two model ids name the same model, ignoring case and treating `.`
/// and `-` as the same character.
fn idsMatch(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |left, right| {
        const x = if (left == '.') '-' else std.ascii.toLower(left);
        const y = if (right == '.') '-' else std.ascii.toLower(right);
        if (x != y) return false;
    }
    return true;
}

const preferred_providers = [_][]const u8{ "anthropic", "openai", "google" };

fn fuzzyId(entry: *const ModelMeta, model_id: []const u8, bare: []const u8) bool {
    return idsMatch(entry.id, model_id) or idsMatch(entry.id, bare);
}

fn preferredIndex(provider: []const u8) ?u8 {
    for (preferred_providers, 0..) |preferred, idx| {
        if (std.mem.eql(u8, provider, preferred)) return @intCast(idx);
    }
    return null;
}

fn metaRank(entry: *const ModelMeta, provider_name: []const u8, model_id: []const u8, hint: Hint) ?u8 {
    if (sameProvider(entry.provider, provider_name, hint)) {
        if (exactId(entry, model_id, hint.bare)) return 0;
        if (fuzzyId(entry, model_id, hint.bare)) return 1;
    }
    if (entry.provider.len == 0) {
        if (exactId(entry, model_id, hint.bare)) return 2;
        if (fuzzyId(entry, model_id, hint.bare)) return 3;
    }
    if (std.mem.eql(u8, entry.id, model_id)) {
        return if (preferredIndex(entry.provider)) |idx| 4 + idx else 7;
    }
    if (std.mem.eql(u8, entry.id, hint.bare)) {
        return if (preferredIndex(entry.provider)) |idx| 8 + idx else 11;
    }
    if (fuzzyId(entry, model_id, hint.bare)) {
        return if (preferredIndex(entry.provider)) |idx| 12 + idx else 15;
    }
    return null;
}

/// The metadata that best fits the model `model_id` of `provider_name`.
fn findMeta(meta: Metadata, provider_name: []const u8, model_id: []const u8) ?*const ModelMeta {
    const hint = hintOf(model_id);
    var best: ?*const ModelMeta = null;
    var best_rank: u8 = std.math.maxInt(u8);
    for (meta.entries) |*entry| {
        const rank = metaRank(entry, provider_name, model_id, hint) orelse continue;
        if (rank == 0) return entry;
        if (rank < best_rank) {
            best = entry;
            best_rank = rank;
        }
    }
    return best;
}

/// `static` and the models of `remote` whose names are not in `static`.
pub fn merge(
    arena: Allocator,
    static: []const config.Model,
    remote: []const config.Model,
) error{OutOfMemory}![]const config.Model {
    var list: std.ArrayList(config.Model) = .empty;
    try list.appendSlice(arena, static);
    outer: for (remote) |model| {
        for (static) |known| if (std.mem.eql(u8, known.name, model.name)) continue :outer;
        var marked = model;
        marked.remote = true;
        try list.append(arena, marked);
    }
    return list.items;
}

const testing = std.testing;

test "the copy of a catalog is in the XDG cache directory, or below the home directory" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    try testing.expectError(error.NoHome, cachePath(arena, &env, "p"));
    try env.put("HOME", "/home/u");
    try testing.expectEqualStrings("/home/u/.cache/jig/catalogs/p.json", try cachePath(arena, &env, "p"));
    try env.put("XDG_CACHE_HOME", "/cache");
    try testing.expectEqualStrings("/cache/jig/catalogs/p.json", try cachePath(arena, &env, "p"));
}

test "saved catalog copy loads its etag and drops old tag when missing" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    const path = try Io.Dir.path.join(arena, &.{ dir, "catalogs", "p.json" });

    try testing.expectEqual(null, try load(arena, testing.io, path));
    try save(arena, testing.io, path, .{ .body = "{\"data\":[]}", .etag = "\"v1\"" });
    const first = (try load(arena, testing.io, path)).?;
    try testing.expectEqualStrings("{\"data\":[]}", first.body);
    try testing.expectEqualStrings("\"v1\"", first.etag.?);

    try save(arena, testing.io, path, .{ .body = "{}" });
    const second = (try load(arena, testing.io, path)).?;
    try testing.expectEqualStrings("{}", second.body);
    try testing.expectEqual(null, second.etag);
}

test "OpenAI catalog parser extracts models by id and rejects invalid shapes" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var reason: []const u8 = "";
    var body = ("{\"object\":\"list\",\"data\":[{\"id\":\"org/a\",\"object\":\"model\",\"max_model_len\":8192}," ++
        "{\"id\":\"b\"}]}").*;
    const list = try parseOpenAi(arena, &body, &reason);
    @memset(&body, ' ');
    try testing.expectEqual(2, list.len);
    try testing.expectEqualStrings("org/a", list[0].name);
    try testing.expectEqualStrings("org/a", list[0].id);
    try testing.expectEqual(0, list[0].context_window);
    try testing.expectEqualStrings("b", list[1].name);
    try testing.expectError(error.Invalid, parseOpenAi(arena, "{\"models\":[]}", &reason));
    try testing.expectEqualStrings("it is not a list of models in the OpenAI form", reason);
}

test "a model that is given wins over a remote one with the same name" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const merged = try merge(
        arena_state.allocator(),
        &.{.{ .name = "a", .id = "mine", .context_window = 10 }},
        &.{ .{ .name = "a", .id = "a" }, .{ .name = "b", .id = "b" } },
    );
    try testing.expectEqual(2, merged.len);
    try testing.expectEqualStrings("mine", merged[0].id);
    try testing.expect(!merged[0].remote);
    try testing.expectEqualStrings("b", merged[1].name);
    try testing.expect(merged[1].remote);
}

/// Serves one canned HTTP response on a local port and records the request.
/// For tests.
pub const TestServer = struct {
    io: Io,
    server: Io.net.Server,
    response: []const u8,
    request: std.ArrayList(u8) = .empty,
    task: Io.Future(anyerror!void),
    url_buffer: [64]u8 = undefined,

    pub fn start(self: *TestServer, io: Io, response: []const u8) !void {
        const address: Io.net.IpAddress = try .parse("127.0.0.1", 0);
        const server = address.listen(io, .{}) catch |err| switch (err) {
            error.Unexpected => return error.SkipZigTest,
            else => |e| return e,
        };
        self.* = .{ .io = io, .server = server, .response = response, .task = undefined };
        self.task = try io.concurrent(respond, .{self});
    }

    pub fn deinit(self: *TestServer) void {
        // ziglint-ignore: Z026
        self.task.cancel(self.io) catch {};
        self.server.deinit(self.io);
        self.request.deinit(testing.allocator);
        self.* = undefined;
    }

    pub fn received(self: *TestServer) ![]const u8 {
        try self.task.await(self.io);
        return self.request.items;
    }

    pub fn url(self: *TestServer) []const u8 {
        return std.mem.print(
            &self.url_buffer,
            "http://127.0.0.1:{d}/v1/models",
            .{self.server.socket.address.getPort()},
        ) catch unreachable;
    }

    fn respond(self: *TestServer) anyerror!void {
        const connection = try self.server.accept(self.io);
        defer connection.close(self.io);
        var read_buffer: [4096]u8 = undefined;
        var reader = connection.reader(self.io, &read_buffer);
        while (true) {
            const line = try reader.interface.takeDelimiterInclusive('\n');
            try self.request.appendSlice(testing.allocator, line);
            if (std.mem.eql(u8, line, "\r\n")) break;
        }
        var write_buffer: [4096]u8 = undefined;
        var writer = connection.writer(self.io, &write_buffer);
        try writer.interface.writeAll(self.response);
        try writer.interface.flush();
    }
};

const Percents = struct {
    seen: std.ArrayList(u8) = .empty,

    fn report(ctx: *anyopaque, percent: u8) void {
        const self: *Percents = @ptrCast(@alignCast(ctx));
        // ziglint-ignore: Z026
        self.seen.append(testing.allocator, percent) catch {};
    }
};

fn fetchFrom(
    arena: Allocator,
    server: *TestServer,
    etag: ?[]const u8,
    progress: ?Progress,
    reason: *[]const u8,
) FetchError!Fetched {
    const request: config.Provider.CatalogRequest = .{
        .url = server.url(),
        .credential = .{ .name = "authorization", .value = "Bearer secret" },
        .headers = &.{.{ .name = "x-list", .value = "all" }},
        .parse = null,
    };
    var client: http_client.Client = .{ .allocator = testing.allocator, .io = server.io };
    defer client.deinit();
    return fetch(&client, arena, server.io, request, etag, progress, .fromSeconds(5), reason);
}

test "catalog fetch sends credentials, headers and etag while reporting progress" {
    const body = "{\"data\":[{\"id\":\"a\"}]}";
    var server: TestServer = undefined;
    try server.start(
        testing.io,
        std.fmt.comptimePrint(
            "HTTP/1.1 200 OK\r\netag: \"v2\"\r\ncontent-length: {d}\r\nconnection: close\r\n\r\n{s}",
            .{ body.len, body },
        ),
    );
    defer server.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var percents: Percents = .{};
    defer percents.seen.deinit(testing.allocator);
    var reason: []const u8 = "";

    const fetched = try fetchFrom(
        arena_state.allocator(),
        &server,
        "\"v1\"",
        .{ .ctx = &percents, .report = Percents.report },
        &reason,
    );
    try testing.expectEqualStrings(body, fetched.new.body);
    try testing.expectEqualStrings("\"v2\"", fetched.new.etag.?);
    try testing.expectEqualSlices(u8, &.{100}, percents.seen.items);

    const request = try server.received();
    try testing.expectStringStartsWith(request, "GET /v1/models HTTP/1.1\r\n");
    try testing.expect(std.mem.find(u8, request, "\r\nauthorization: Bearer secret\r\n") != null);
    try testing.expect(std.mem.find(u8, request, "\r\nx-list: all\r\n") != null);
    try testing.expect(std.mem.find(u8, request, "\r\nif-none-match: \"v1\"\r\n") != null);
}

test "catalog fetch handles 304 not modified and reports failure reasons" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var reason: []const u8 = "";
    {
        var server: TestServer = undefined;
        try server.start(testing.io, "HTTP/1.1 304 Not Modified\r\nconnection: close\r\n\r\n");
        defer server.deinit();
        try testing.expectEqual(Fetched.not_modified, try fetchFrom(arena, &server, "\"v1\"", null, &reason));
    }
    {
        var server: TestServer = undefined;
        try server.start(testing.io, "HTTP/1.1 404 Not Found\r\ncontent-length: 0\r\nconnection: close\r\n\r\n");
        defer server.deinit();
        try testing.expectError(error.Failed, fetchFrom(arena, &server, null, null, &reason));
        try testing.expectEqualStrings("HTTP 404", reason);
    }
    {
        var server: TestServer = undefined;
        try server.start(testing.io, "HTTP/1.1 304 Not Modified\r\nconnection: close\r\n\r\n");
        defer server.deinit();
        try testing.expectError(error.Failed, fetchFrom(arena, &server, null, null, &reason));
        try testing.expectEqualStrings("HTTP 304 without a copy", reason);
    }
}

test "a fetch does not follow a redirect, which would take the credential to another place" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var server: TestServer = undefined;
    try server.start(
        testing.io,
        "HTTP/1.1 302 Found\r\nlocation: http://127.0.0.1:1/elsewhere\r\ncontent-length: 0\r\nconnection: " ++
            "close\r\n\r\n",
    );
    defer server.deinit();
    var reason: []const u8 = "";
    try testing.expectError(error.Failed, fetchFrom(arena_state.allocator(), &server, null, null, &reason));
    try testing.expectEqualStrings("HTTP 302", reason);
}

test "catalog fetch cancels promptly during stalled TLS handshake and stalled body" {
    const io = testing.io;
    const StallServer = struct {
        fn run(l: *Io.net.Server, io_arg: Io, send_head: bool, accepted: *Io.Event, done: *Io.Event) void {
            var conn = l.accept(io_arg) catch return;
            defer conn.close(io_arg);
            if (send_head) {
                var rbuf: [512]u8 = undefined;
                var sr = conn.reader(io_arg, &rbuf);
                while (sr.interface.takeDelimiter('\n') catch null) |line| {
                    if (line.len <= 1) break;
                }
                var wbuf: [256]u8 = undefined;
                var sw = conn.writer(io_arg, &wbuf);
                // ziglint-ignore: Z026
                sw.interface.writeAll("HTTP/1.1 200 OK\r\ncontent-length: 100\r\n\r\n{\"data\":[") catch {};
                // ziglint-ignore: Z026
                sw.interface.flush() catch {};
            }
            accepted.set(io_arg);
            done.wait(io_arg) catch {}; // ziglint-ignore: Z026
        }
    };

    inline for (.{ false, true }) |send_head| {
        const addr: Io.net.IpAddress = .{ .ip4 = Io.net.Ip4Address.loopback(0) };
        var listener = try addr.listen(io, .{ .reuse_address = true });
        defer listener.deinit(io);
        const port = listener.socket.address.getPort();

        var accepted: Io.Event = .unset;
        var done: Io.Event = .unset;
        var server_task = try io.concurrent(StallServer.run, .{ &listener, io, send_head, &accepted, &done });
        defer {
            done.set(io);
            server_task.cancel(io);
        }

        var client: http_client.Client = .{ .allocator = testing.allocator, .io = io };
        defer client.deinit();
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        var url_buf: [64]u8 = undefined;
        const scheme = if (send_head) "http" else "https";
        const url = try std.mem.print(&url_buf, "{s}://127.0.0.1:{d}/models", .{ scheme, port });
        var reason: []const u8 = "";

        const Runner = struct {
            fn go(c: *http_client.Client, a: Allocator, io_arg: Io, u: []const u8, r: *[]const u8) FetchError!Fetched {
                return fetch(
                    c,
                    a,
                    io_arg,
                    .{ .url = u, .credential = null, .headers = &.{}, .credential_header = null, .parse = null },
                    null,
                    null,
                    .fromSeconds(30),
                    r,
                );
            }
        };
        var task = try io.concurrent(Runner.go, .{ &client, arena_state.allocator(), io, url, &reason });
        try accepted.waitTimeout(io, .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } });
        const started = Io.Clock.awake.now(io);
        const result = task.cancel(io);
        const elapsed_ms = @divTrunc(started.untilNow(io, .awake).nanoseconds, std.time.ns_per_ms);
        try testing.expectError(error.Canceled, result);
        try testing.expect(elapsed_ms < 1000);
    }
}

test "the Gemini catalog parser keeps models that generate content" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var reason: []const u8 = "";
    var body = ("{\"models\":[" ++
        "{\"name\":\"models/gemini-4\",\"inputTokenLimit\":1048576,\"outputTokenLimit\":65536," ++
        "\"supportedGenerationMethods\":[\"generateContent\",\"countTokens\"]}," ++
        "{\"name\":\"models/embed\",\"supportedGenerationMethods\":[\"embedContent\"]}," ++
        "{\"name\":\"models/plain\"}," ++
        "{\"name\":\"models/zero\",\"outputTokenLimit\":0,\"supportedGenerationMethods\":[\"generateContent\"]}," ++
        "{\"name\":\"models/\",\"supportedGenerationMethods\":[\"generateContent\"]}]}").*;
    const list = try parseGemini(arena, &body, &reason);
    @memset(&body, ' ');
    try testing.expectEqual(2, list.len);
    try testing.expectEqualStrings("gemini-4", list[0].name);
    try testing.expectEqualStrings("gemini-4", list[0].id);
    try testing.expectEqualStrings("./gemini-4:streamGenerateContent?alt=sse", list[0].url.?);
    try testing.expectEqual(1_048_576, list[0].context_window);
    try testing.expectEqual(@as(?u32, 65_536), list[0].max_output);
    try testing.expectEqualStrings("zero", list[1].name);
    try testing.expectEqual(0, list[1].context_window);
    try testing.expectEqual(@as(?u32, null), list[1].max_output);
    try testing.expectEqualStrings("./zero:streamGenerateContent?alt=sse", list[1].url.?);
    try testing.expectError(error.Invalid, parseGemini(arena, "{\"data\":[]}", &reason));
    try testing.expectEqualStrings("it is not a list of models in the Gemini form", reason);
}

test "the OpenAI catalog parser reads limits and OpenRouter prices when present" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var reason: []const u8 = "";
    const body =
        \\{"data":[
        \\  {"id":"a","context_length":200000,"max_tokens":8192},
        \\  {"id":"b","max_input_tokens":100000,"top_provider":{"max_completion_tokens":4096}},
        \\  {"id":"c","pricing":{"prompt":"0.000003","completion":"0.000015",
        \\    "input_cache_read":"0.0000003","input_cache_write":"0.00000375"}},
        \\  {"id":"d","context_length":0,"max_tokens":0,"pricing":{"prompt":"-1","completion":"NaN"}},
        \\  {"id":"e","pricing":{"prompt":"1e308"}}
        \\]}
    ;
    const list = try parseOpenAi(arena, body, &reason);
    try testing.expectEqual(5, list.len);
    try testing.expectEqual(200_000, list[0].context_window);
    try testing.expectEqual(@as(?u32, 8192), list[0].max_output);
    try testing.expectEqual(@as(?meter.Cost, null), list[0].cost);
    try testing.expectEqual(100_000, list[1].context_window);
    try testing.expectEqual(@as(?u32, 4096), list[1].max_output);
    try testing.expectEqual(
        meter.Cost{ .input = 3, .output = 15, .cache_read = 0.3, .cache_write = 3.75 },
        list[2].cost.?,
    );
    try testing.expectEqual(0, list[3].context_window);
    try testing.expectEqual(@as(?u32, null), list[3].max_output);
    try testing.expectEqual(@as(?meter.Cost, null), list[3].cost);
    try testing.expectEqual(@as(?meter.Cost, null), list[4].cost);
}

test "the models.dev catalog parser extracts limits, prices and modalities" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var reason: []const u8 = "";
    const body =
        \\{
        \\  "alpha": {"models": {
        \\    "big": {"limit": {"context": 200000, "output": 64000},
        \\             "cost": {"input": 3, "output": 15, "cache_read": 0.3, "cache_write": 3.75},
        \\             "modalities": {"input": ["text", "image"], "output": ["text"]},
        \\             "reasoning": true},
        \\    "speech": {"modalities": {"input": ["text"], "output": ["audio"]}},
        \\    "plain": {"cost": {"input": 1}}
        \\  }},
        \\  "beta": {"models": {"small": {"limit": {"context": 8000}}}}
        \\}
    ;
    const meta = try parseModelsDev(testing.allocator, arena, body, &reason);
    try testing.expectEqual(4, meta.entries.len);
    const big = findMeta(meta, "alpha", "big").?;
    try testing.expectEqual(200_000, big.context_window);
    try testing.expectEqual(@as(?u32, 64_000), big.max_output);
    try testing.expectEqual(
        meter.Cost{ .input = 3, .output = 15, .cache_read = 0.3, .cache_write = 3.75 },
        big.cost.?,
    );
    try testing.expect(big.images);
    try testing.expect(!big.non_text_output);
    try testing.expect(big.reasoning);
    const speech = findMeta(meta, "alpha", "speech").?;
    try testing.expect(speech.non_text_output);
    try testing.expect(!speech.images);
    try testing.expectEqual(@as(?u32, null), speech.max_output);
    try testing.expectEqual(0, speech.context_window);
    try testing.expectEqual(meter.Cost{ .input = 1 }, findMeta(meta, "alpha", "plain").?.cost.?);
    try testing.expectEqual(8000, findMeta(meta, "beta", "small").?.context_window);
    try testing.expectError(error.Invalid, parseModelsDev(testing.allocator, arena, "[]", &reason));
    try testing.expectEqualStrings("it is not a list of models in the models.dev form", reason);
}

test "the models.dev catalog parser extracts reasoning options and toggles" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var reason: []const u8 = "";
    const body =
        \\{
        \\  "anthropic": {"models": {
        \\    "claude-toggle": {
        \\      "reasoning": true,
        \\      "reasoning_options": [
        \\        {"type": "toggle"},
        \\        {"type": "effort", "values": ["low", "medium", "high", "xhigh", "max"]}
        \\      ]
        \\    },
        \\    "claude-always": {
        \\      "reasoning": true,
        \\      "reasoning_options": [
        \\        {"type": "effort", "values": ["low", "medium", "high", "xhigh", "max"]}
        \\      ]
        \\    }
        \\  }},
        \\  "openai": {"models": {
        \\    "gpt-x": {
        \\      "reasoning": true,
        \\      "reasoning_options": [
        \\        {"type": "effort", "values": ["none", "minimal", "medium", "high", "xhigh"]}
        \\      ]
        \\    }
        \\  }},
        \\  "other": {"models": {
        \\    "m": {
        \\      "reasoning": true,
        \\      "reasoning_options": [
        \\        {"type": "effort", "values": ["low", "high"]}
        \\      ]
        \\    }
        \\  }},
        \\  "workers": {"models": {
        \\    "@ns/org/m": {
        \\      "reasoning": true,
        \\      "reasoning_options": [
        \\        {"type": "toggle"},
        \\        {"type": "effort", "values": ["low", "high", "max"]}
        \\      ]
        \\    }
        \\  }}
        \\}
    ;
    const meta = try parseModelsDev(testing.allocator, arena, body, &reason);
    const list = [_]config.Model{
        .{ .name = "ct", .id = "claude-toggle", .shape = .anthropic_messages },
        .{ .name = "ca", .id = "claude-always", .shape = .anthropic_messages },
        .{ .name = "gx", .id = "gpt-x", .shape = .openai_responses },
        .{ .name = "wm", .id = "@ns/org/m", .shape = .chat_completions },
    };
    const out = try enrich(arena, "gateway", .chat_completions, &list, meta);

    try testing.expectEqualStrings("disabled", out[0].levels.off.?);
    try testing.expectEqualStrings("low", out[0].levels.low.?);
    try testing.expectEqualStrings("max", out[0].levels.max.?);

    try testing.expectEqual(@as(?[]const u8, null), out[1].levels.off);
    try testing.expectEqualStrings("low", out[1].levels.low.?);
    try testing.expectEqualStrings("max", out[1].levels.max.?);

    try testing.expectEqualStrings("none", out[2].levels.off.?);
    try testing.expectEqualStrings("minimal", out[2].levels.low.?);
    try testing.expectEqualStrings("medium", out[2].levels.medium.?);
    try testing.expectEqualStrings("high", out[2].levels.high.?);
    try testing.expectEqualStrings("xhigh", out[2].levels.max.?);

    try testing.expectEqual(@as(?[]const u8, null), out[3].levels.off);
    try testing.expectEqualStrings("low", out[3].levels.low.?);
    try testing.expectEqual(@as(?[]const u8, null), out[3].levels.medium);
    try testing.expectEqualStrings("high", out[3].levels.high.?);
    try testing.expectEqualStrings("max", out[3].levels.max.?);
}

test "enrichment fills only unset fields and never overwrites explicit ones" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const meta: Metadata = .{ .entries = &.{
        .{
            .provider = "alpha",
            .id = "big",
            .context_window = 200_000,
            .max_output = 64_000,
            .cost = .{ .input = 3, .output = 15 },
            .images = true,
            .reasoning = true,
            .cache_ttl = 60,
        },
        .{ .provider = "alpha", .id = "speech", .non_text_output = true },
        .{ .provider = "alpha", .id = "claude-opus-5.5" },
    } };
    const list = [_]config.Model{
        .{
            .name = "big",
            .id = "big",
            .context_window = 1_000,
            .max_output = 100,
            .cost = .{ .input = 1 },
            .images = true,
        },
        .{ .name = "new", .id = "new" },
        .{ .name = "speech", .id = "speech", .remote = true },
        .{ .name = "speech", .id = "speech" },
        .{ .name = "opus", .id = "gateway/claude-opus-5-5" },
    };
    const out = try enrich(arena, "alpha", .anthropic_messages, &list, meta);
    try testing.expectEqual(4, out.len);
    try testing.expectEqual(1_000, out[0].context_window);
    try testing.expectEqual(@as(?u32, 100), out[0].max_output);
    try testing.expectEqual(meter.Cost{ .input = 1 }, out[0].cost.?);
    try testing.expectEqual(@as(?u32, 60), out[0].cache_ttl);
    try testing.expectEqualStrings("low", out[0].levels.low.?);
    try testing.expectEqualStrings("max", out[0].levels.max.?);
    try testing.expectEqualStrings("new", out[1].name);
    try testing.expectEqual(@as(?meter.Cost, null), out[1].cost);
    try testing.expectEqual(@as(?[]const u8, null), out[1].levels.low);
    try testing.expectEqualStrings("speech", out[2].name);
    try testing.expect(!out[2].remote);
    try testing.expectEqualStrings("opus", out[3].name);
    try testing.expectEqual(0, out[3].context_window);
}

test "enrichment matches prefixed ids, punctuation and preferred providers" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const meta: Metadata = .{ .entries = &.{
        .{ .provider = "other", .id = "gpt-6", .context_window = 1 },
        .{ .provider = "openai", .id = "gpt-6", .context_window = 2 },
        .{ .provider = "anthropic", .id = "claude-opus-5.5", .context_window = 3 },
    } };
    const list = [_]config.Model{
        .{ .name = "gpt", .id = "gpt-6" },
        .{ .name = "opus", .id = "anthropic/claude-opus-5.5" },
        .{ .name = "dotted", .id = "claude-opus-5-5" },
        .{ .name = "cloud", .id = "@cf/meta/llama-3.3-70b-instruct-fp8-fast" },
    };
    const out = try enrich(arena, "gateway", .chat_completions, &list, meta);
    try testing.expectEqual(2, out[0].context_window);
    try testing.expectEqual(3, out[1].context_window);
    try testing.expectEqual(3, out[2].context_window);
    try testing.expectEqual(0, out[3].context_window);
    const empty = try enrich(arena, "gateway", .chat_completions, &list, .{});
    try testing.expectEqual(list[0..].ptr, empty.ptr);
}

test "metadata of parsed models keeps provider, id and reasoning" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const list = [_]config.Model{
        .{ .name = "alpha/big", .id = "big", .context_window = 100, .levels = .{ .high = "high" } },
        .{ .name = "small", .id = "s", .cache_ttl = 30 },
    };
    const meta = try metadataFromModels(arena, &list);
    try testing.expectEqual(2, meta.entries.len);
    try testing.expectEqualStrings("alpha", meta.entries[0].provider);
    try testing.expectEqualStrings("big", meta.entries[0].id);
    try testing.expect(meta.entries[0].reasoning);
    try testing.expectEqualStrings("", meta.entries[1].provider);
    try testing.expectEqualStrings("s", meta.entries[1].id);
    try testing.expect(!meta.entries[1].reasoning);
    try testing.expectEqual(@as(?u32, 30), meta.entries[1].cache_ttl);
}

test "enrichment uses a model's own shape and fuzzy-matches prefixed ids" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const meta: Metadata = .{ .entries = &.{
        .{ .provider = "", .id = "vendor/model-4.5", .context_window = 50_000, .reasoning = true },
        .{ .provider = "alpha", .id = "reasoner", .context_window = 100_000, .reasoning = true },
    } };
    const list = [_]config.Model{
        .{ .name = "prefixed", .id = "vendor/model-4-5", .shape = .openai_responses },
        .{ .name = "override", .id = "reasoner", .shape = .anthropic_messages },
    };
    const out = try enrich(arena, "alpha", .chat_completions, &list, meta);
    try testing.expectEqual(50_000, out[0].context_window);
    try testing.expectEqualStrings("xhigh", out[0].levels.max.?);
    try testing.expectEqual(100_000, out[1].context_window);
    try testing.expectEqualStrings("max", out[1].levels.max.?);
}

test "catalog enrich copies matched level strings so metadata arena can be freed" {
    var out_arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer out_arena.deinit();
    var meta_arena: std.heap.ArenaAllocator = .init(testing.allocator);
    const meta_alloc = meta_arena.allocator();
    const entries = try meta_alloc.dupe(ModelMeta, &.{
        .{
            .provider = "alpha",
            .id = "reasoner",
            .context_window = 100_000,
            .levels = .{
                .low = try meta_alloc.dupe(u8, "custom-low"),
                .high = try meta_alloc.dupe(u8, "custom-high"),
            },
        },
    });
    const list = [_]config.Model{
        .{ .name = "reasoner", .id = "reasoner" },
    };
    const out = try enrich(out_arena.allocator(), "alpha", .chat_completions, &list, .{ .entries = entries });
    meta_arena.deinit();
    try testing.expectEqualStrings("custom-low", out[0].levels.low.?);
    try testing.expectEqualStrings("custom-high", out[0].levels.high.?);
}
