//! The providers, the models and the defaults of jig.

const std = @import("std");
const models = @import("models.zig");

const Allocator = std.mem.Allocator;
const Environ = std.process.Environ;

/// The API that a provider speaks.
pub const Shape = enum { chat_completions };

pub const Header = struct { name: []const u8, value: []const u8 };

/// What the provider calls each reasoning level. Null for a level the model
/// does not support.
pub const Levels = struct {
    off: ?[]const u8 = null,
    low: ?[]const u8 = null,
    medium: ?[]const u8 = null,
    high: ?[]const u8 = null,
    max: ?[]const u8 = null,
};

pub const Model = struct {
    /// The short name that a user types and a UI shows.
    name: []const u8,
    /// The name the provider knows the model by.
    id: []const u8,
    levels: Levels = .{},
    /// In tokens. Zero when unknown.
    context_window: u32 = 0,
    /// The most tokens one reply may hold. The server default can be too
    /// small for a tool call that writes a file.
    max_output: u32 = 16 * 1024,
    /// In USD per million tokens. Null when the price is unknown.
    cost: ?models.Cost = null,
};

/// A provider as it is given. A field that is null keeps the value of an
/// earlier provider with the same name.
pub const ProviderEntry = struct {
    name: []const u8,
    shape: ?Shape = null,
    /// `${NAME}` stands for the environment variable NAME.
    url: ?[]const u8 = null,
    /// `${NAME}` stands for the environment variable NAME. Null for a
    /// provider that takes no token.
    token: ?[]const u8 = null,
    /// The header that carries the id of the session.
    session_header: ?[]const u8 = null,
    /// Sent with every request. `${NAME}` in a value stands for the
    /// environment variable NAME.
    headers: ?[]const Header = null,
    models: []const Model = &.{},
};

/// A set of providers and models, and what a new session starts with.
pub const File = struct {
    /// The model that a new session starts with.
    model: ?[]const u8 = null,
    /// The reasoning level that a new session starts with.
    thinking: ?models.Level = null,
    providers: []const ProviderEntry = &.{},
};

/// The providers and models that jig has without an `init.lua`.
pub const builtin_providers: []const ProviderEntry = @import("providers.zon");

/// What jig starts with, before the config of the user.
pub const builtin: File = .{
    .model = "deepseek-v4.1-flash",
    .thinking = .medium,
    .providers = builtin_providers,
};

/// The name that jig keeps for its scripted provider.
pub const fake_provider = "fake";

/// A provider that can be used.
pub const Provider = struct {
    name: []const u8,
    shape: Shape,
    url: []const u8,
    /// Null when the provider takes none.
    token: ?[]const u8,
    session_header: ?[]const u8,
    headers: []const Header,
};

pub const Config = struct {
    model: []const u8,
    level: models.Level,
    /// The models of all providers, also of the ones that cannot be used.
    models: []const models.Entry,
    /// Only the providers that can be used.
    providers: []const Provider,
    unavailable: []const Unavailable,
    /// What a user must know about the config, one line each.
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

/// The directory of the user's config.
pub fn dir(arena: Allocator, env: *const Environ.Map) error{ OutOfMemory, NoHome }![]const u8 {
    if (env.get("XDG_CONFIG_HOME")) |home| if (home.len > 0) {
        return std.fs.path.join(arena, &.{ home, "jig" });
    };
    const home = env.get("HOME") orelse return error.NoHome;
    return std.fs.path.join(arena, &.{ home, ".config", "jig" });
}

/// The config from the built-in file and then from each of `more`, in
/// order. A later provider with the name of an earlier one changes the
/// fields that it gives, and a later model with the name of an earlier one
/// replaces it. The result lives in `arena`, in `more` and in `env`.
pub fn build(arena: Allocator, more: []const File, env: *const Environ.Map) error{OutOfMemory}!Config {
    var builder: Builder = .{ .arena = arena };
    try builder.apply(builtin);
    for (more) |file| try builder.apply(file);

    var usable: std.ArrayList(Provider) = .empty;
    var unavailable: std.ArrayList(Config.Unavailable) = .empty;
    for (builder.providers.items) |entry| {
        var missing: []const u8 = undefined;
        if (resolve(arena, entry, env, &missing)) |provider| {
            try usable.append(arena, provider);
        } else |err| {
            const reason = switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.NotSet => try std.fmt.allocPrint(arena, "{s} is not set", .{missing}),
                error.BadUrl => "its url is not valid",
            };
            try unavailable.append(arena, .{ .name = entry.name, .reason = reason });
            try builder.note("the provider {s} is not available: {s}", .{ entry.name, reason });
        }
    }
    return .{
        .model = builder.model,
        .level = builder.level,
        .models = builder.models.items,
        .providers = usable.items,
        .unavailable = unavailable.items,
        .notices = builder.notices.items,
    };
}

const Builder = struct {
    arena: Allocator,
    model: []const u8 = "",
    level: models.Level = models.default_level,
    providers: std.ArrayList(ProviderEntry) = .empty,
    models: std.ArrayList(models.Entry) = .empty,
    notices: std.ArrayList([]const u8) = .empty,

    fn note(self: *Builder, comptime format: []const u8, args: anytype) !void {
        try self.notices.append(self.arena, try std.fmt.allocPrint(self.arena, format, args));
    }

    fn apply(self: *Builder, file: File) !void {
        if (file.model) |name| self.model = name;
        if (file.thinking) |level| self.level = level;
        for (file.providers) |given| {
            if (std.mem.eql(u8, given.name, fake_provider)) {
                try self.note("the provider name {s} is taken; choose another", .{fake_provider});
                continue;
            }
            if (self.find(given.name)) |known| {
                inline for (.{ "shape", "url", "token", "session_header", "headers" }) |field| {
                    if (@field(given, field)) |value| @field(known, field) = value;
                }
            } else if (given.url == null) {
                try self.note("the provider {s} has no url", .{given.name});
                continue;
            } else {
                try self.providers.append(self.arena, given);
            }
            for (given.models) |model| {
                var entry: models.Entry = .{
                    .name = model.name,
                    .id = model.id,
                    .provider = given.name,
                    .context_window = model.context_window,
                    .max_output = model.max_output,
                    .cost = model.cost,
                };
                inline for (comptime std.enums.values(models.Level)) |level| {
                    entry.levels.set(level, @field(model.levels, @tagName(level)));
                }
                if (models.indexOf(self.models.items, model.name)) |at| {
                    self.models.items[at] = entry;
                } else {
                    try self.models.append(self.arena, entry);
                }
            }
        }
    }

    fn find(self: *Builder, name: []const u8) ?*ProviderEntry {
        for (self.providers.items) |*entry| {
            if (std.mem.eql(u8, entry.name, name)) {
                return entry;
            }
        }
        return null;
    }
};

const ResolveError = error{ OutOfMemory, NotSet, BadUrl };

/// With `error.NotSet`, `missing` is the name of the variable.
fn resolve(arena: Allocator, entry: ProviderEntry, env: *const Environ.Map, missing: *[]const u8) ResolveError!Provider {
    const url = try expand(arena, entry.url.?, env, missing);
    _ = std.Uri.parse(url) catch return error.BadUrl;
    const given = entry.headers orelse &.{};
    const headers = try arena.alloc(Header, given.len);
    for (headers, given) |*header, source| {
        header.* = .{ .name = source.name, .value = try expand(arena, source.value, env, missing) };
    }
    const token: ?[]const u8 = if (entry.token) |text| try expand(arena, text, env, missing) else null;
    return .{
        .name = entry.name,
        .shape = entry.shape orelse .chat_completions,
        .url = url,
        .token = token,
        .session_header = entry.session_header,
        .headers = headers,
    };
}

/// The names of the environment variables that the tokens and the headers
/// of the built-in providers and of `more` take their values from.
pub fn secretNames(arena: Allocator, more: []const File) Allocator.Error![]const []const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    for ([_][]const File{ &.{builtin}, more }) |files| for (files) |file| for (file.providers) |entry| {
        if (entry.token) |text| try addNames(arena, &names, text);
        for (entry.headers orelse &.{}) |header| try addNames(arena, &names, header.value);
    };
    return names.items;
}

fn addNames(arena: Allocator, names: *std.ArrayList([]const u8), text: []const u8) Allocator.Error!void {
    var rest = text;
    while (std.mem.indexOf(u8, rest, "${")) |start| {
        const end = std.mem.indexOfScalarPos(u8, rest, start, '}') orelse break;
        const name = rest[start + 2 .. end];
        rest = rest[end + 1 ..];
        for (names.items) |known| {
            if (std.mem.eql(u8, known, name)) break;
        } else try names.append(arena, name);
    }
}

/// `text` with the value of the environment variable NAME in the place of
/// each `${NAME}`. With `error.NotSet`, `missing` is the name of the variable.
pub fn expand(arena: Allocator, text: []const u8, env: *const Environ.Map, missing: *[]const u8) error{ OutOfMemory, NotSet }![]const u8 {
    if (std.mem.indexOf(u8, text, "${") == null) {
        return text;
    }
    var out: std.ArrayList(u8) = .empty;
    var rest = text;
    while (std.mem.indexOf(u8, rest, "${")) |start| {
        const end = std.mem.indexOfScalarPos(u8, rest, start, '}') orelse break;
        const name = rest[start + 2 .. end];
        try out.appendSlice(arena, rest[0..start]);
        try out.appendSlice(arena, env.get(name) orelse {
            missing.* = name;
            return error.NotSet;
        });
        rest = rest[end + 1 ..];
    }
    try out.appendSlice(arena, rest);
    return out.items;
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
    }

    fn build(self: *Fixture, more: []const File) !Config {
        return config.build(self.arena_state.allocator(), more, &self.env);
    }
};

const config = @This();
const cloudflare = [_][2][]const u8{ .{ "CLOUDFLARE_ACCOUNT_ID", "acct" }, .{ "CLOUDFLARE_API_TOKEN", "secret" } };

test "the built-in config gives the three Workers AI models and their provider" {
    var fixture: Fixture = undefined;
    try fixture.init(&cloudflare);
    defer fixture.deinit();
    const built = try fixture.build(&.{});

    try testing.expectEqualStrings("deepseek-v4.1-flash", built.model);
    try testing.expectEqual(models.Level.medium, built.level);
    try testing.expectEqual(0, built.notices.len);
    try testing.expectEqual(3, built.models.len);

    const deepseek = built.models[0];
    try testing.expectEqualStrings("deepseek-v4.1-flash", deepseek.name);
    try testing.expectEqualStrings("@cf/deepseek-ai/deepseek-v4.1-flash-1017", deepseek.id);
    try testing.expectEqualStrings("workers_ai", deepseek.provider);
    try testing.expectEqual(1_048_576, deepseek.context_window);
    try testing.expectEqual(16 * 1024, deepseek.max_output);
    try testing.expectEqual(models.Cost{ .input = 0.30, .output = 1.20, .cache_read = 0.006 }, deepseek.cost.?);
    try testing.expectEqualStrings("none", deepseek.levels.get(.off).?);
    try testing.expectEqual(null, deepseek.levels.get(.medium));
    try testing.expectEqualStrings("max", deepseek.levels.get(.max).?);

    const kimi = built.models[1];
    try testing.expectEqualStrings("kimi-k2.6", kimi.name);
    try testing.expectEqualStrings("@cf/moonshotai/kimi-k2.6", kimi.id);
    try testing.expectEqual(262_144, kimi.context_window);
    try testing.expectEqual(models.Cost{ .input = 0.95, .output = 4.00, .cache_read = 0.16 }, kimi.cost.?);
    try testing.expectEqual(null, kimi.levels.get(.low));
    try testing.expectEqualStrings("high", kimi.levels.get(.high).?);

    const oss = built.models[2];
    try testing.expectEqualStrings("gpt-oss-120b", oss.name);
    try testing.expectEqualStrings("@cf/openai/gpt-oss-120b", oss.id);
    try testing.expectEqual(128_000, oss.context_window);
    try testing.expectEqual(models.Cost{ .input = 0.35, .output = 0.75, .cache_read = 0.35 }, oss.cost.?);
    try testing.expectEqual(null, oss.levels.get(.off));
    try testing.expectEqualStrings("medium", oss.levels.get(.medium).?);

    try testing.expectEqual(1, built.providers.len);
    const provider = built.provider("workers_ai").?;
    try testing.expectEqual(Shape.chat_completions, provider.shape);
    try testing.expectEqualStrings("https://api.cloudflare.com/client/v4/accounts/acct/ai/v1/chat/completions", provider.url);
    try testing.expectEqualStrings("secret", provider.token.?);
    try testing.expectEqualStrings("x-session-affinity", provider.session_header.?);
}

test "a later file adds a provider, replaces a model and sets the defaults" {
    var fixture: Fixture = undefined;
    try fixture.init(&(cloudflare ++ .{.{ "LOCAL_KEY", "k" }}));
    defer fixture.deinit();
    const built = try fixture.build(&.{.{
        .model = "qwen",
        .thinking = .high,
        .providers = &.{
            .{
                .name = "local",
                .url = "http://localhost:8080/v1/chat/completions",
                .token = "plain",
                .headers = &.{.{ .name = "x-key", .value = "key ${LOCAL_KEY}!" }},
                .models = &.{
                    .{ .name = "qwen", .id = "qwen3", .levels = .{ .high = "high" }, .max_output = 4096 },
                    .{ .name = "kimi-k2.6", .id = "kimi-local" },
                },
            },
            .{ .name = "workers_ai", .models = &.{.{ .name = "llama", .id = "@cf/meta/llama" }} },
        },
    }});
    try testing.expectEqual(0, built.notices.len);
    try testing.expectEqualStrings("qwen", built.model);
    try testing.expectEqual(models.Level.high, built.level);

    try testing.expectEqual(5, built.models.len);
    try testing.expectEqualStrings("workers_ai", built.models[0].provider);
    // The model keeps its place and is the later one in every field.
    const kimi = built.models[1];
    try testing.expectEqualStrings("kimi-local", kimi.id);
    try testing.expectEqualStrings("local", kimi.provider);
    try testing.expectEqual(null, kimi.cost);
    try testing.expectEqual(0, kimi.context_window);
    try testing.expectEqual(null, kimi.levels.get(.high));
    const qwen = built.models[3];
    try testing.expectEqualStrings("qwen", qwen.name);
    try testing.expectEqualStrings("local", qwen.provider);
    try testing.expectEqual(4096, qwen.max_output);
    try testing.expectEqualStrings("high", qwen.levels.get(.high).?);
    try testing.expectEqualStrings("llama", built.models[4].name);
    try testing.expectEqualStrings("workers_ai", built.models[4].provider);

    try testing.expectEqual(2, built.providers.len);
    const local = built.provider("local").?;
    try testing.expectEqualStrings("http://localhost:8080/v1/chat/completions", local.url);
    try testing.expectEqualStrings("plain", local.token.?);
    try testing.expectEqual(null, local.session_header);
    try testing.expectEqualStrings("x-key", local.headers[0].name);
    try testing.expectEqualStrings("key k!", local.headers[0].value);
    // A provider that is named again keeps the fields that are not given again.
    const workers_ai = built.provider("workers_ai").?;
    try testing.expectEqualStrings("secret", workers_ai.token.?);
    try testing.expect(std.mem.endsWith(u8, workers_ai.url, "/accounts/acct/ai/v1/chat/completions"));
}

test "a later file can change one field of a built-in provider, and the last one counts" {
    var fixture: Fixture = undefined;
    try fixture.init(&.{ .{ "CLOUDFLARE_ACCOUNT_ID", "acct" }, .{ "OTHER_TOKEN", "other" } });
    defer fixture.deinit();
    const built = try fixture.build(&.{
        .{ .providers = &.{.{ .name = "workers_ai", .token = "${NOT_SET}" }} },
        .{ .providers = &.{.{ .name = "workers_ai", .token = "id ${OTHER_TOKEN}" }} },
    });
    try testing.expectEqual(0, built.notices.len);
    try testing.expectEqualStrings("id other", built.provider("workers_ai").?.token.?);
    try testing.expectEqualStrings("deepseek-v4.1-flash", built.model);
    try testing.expectEqual(3, built.models.len);
}

test "a variable that is not set makes its provider unavailable with a notice, and the others still work" {
    var fixture: Fixture = undefined;
    try fixture.init(&.{.{ "CLOUDFLARE_ACCOUNT_ID", "acct" }});
    defer fixture.deinit();
    const built = try fixture.build(&.{.{ .providers = &.{
        .{ .name = "local", .url = "http://localhost/v1", .models = &.{.{ .name = "qwen", .id = "q" }} },
        .{ .name = "far", .url = "https://${FAR_HOST}/v1", .models = &.{.{ .name = "big", .id = "b" }} },
    } }});
    try testing.expectEqual(1, built.providers.len);
    try testing.expectEqual(null, built.provider("local").?.token);
    try testing.expectEqual(null, built.provider("workers_ai"));
    try testing.expectEqual(null, built.whyNot("local"));
    try testing.expectEqualStrings("CLOUDFLARE_API_TOKEN is not set", built.whyNot("workers_ai").?);
    try testing.expectEqualStrings("FAR_HOST is not set", built.whyNot("far").?);
    try testing.expectEqual(2, built.notices.len);
    try testing.expectEqualStrings("the provider workers_ai is not available: CLOUDFLARE_API_TOKEN is not set", built.notices[0]);
    try testing.expectEqualStrings("the provider far is not available: FAR_HOST is not set", built.notices[1]);
    // The models stay known.
    try testing.expectEqual(5, built.models.len);
}

test "a new provider without a url and a provider with the name fake are left out with a notice" {
    var fixture: Fixture = undefined;
    try fixture.init(&cloudflare);
    defer fixture.deinit();
    const built = try fixture.build(&.{.{ .providers = &.{
        .{ .name = "nowhere", .models = &.{.{ .name = "lost", .id = "l" }} },
        .{ .name = "fake", .url = "http://localhost/v1", .models = &.{.{ .name = "mine", .id = "m" }} },
        .{ .name = "odd", .url = "://", .models = &.{.{ .name = "odd-one", .id = "o" }} },
    } }});
    try testing.expectEqual(3, built.notices.len);
    try testing.expectEqualStrings("the provider nowhere has no url", built.notices[0]);
    try testing.expectEqualStrings("the provider name fake is taken; choose another", built.notices[1]);
    try testing.expectEqualStrings("the provider odd is not available: its url is not valid", built.notices[2]);
    try testing.expectEqual(null, models.indexOf(built.models, "lost"));
    try testing.expectEqual(null, models.indexOf(built.models, "mine"));
    try testing.expectEqual(1, built.providers.len);
}

test "a variable is replaced wherever it is named, and text without one stays as it is" {
    var fixture: Fixture = undefined;
    try fixture.init(&.{ .{ "A", "1" }, .{ "EMPTY", "" } });
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    var missing: []const u8 = "";
    try testing.expectEqualStrings("plain", try expand(arena, "plain", &fixture.env, &missing));
    try testing.expectEqualStrings("1-1/", try expand(arena, "${A}-${A}/${EMPTY}", &fixture.env, &missing));
    try testing.expectEqualStrings("1 ${A", try expand(arena, "${A} ${A", &fixture.env, &missing));
    try testing.expectEqualStrings("$A {A}", try expand(arena, "$A {A}", &fixture.env, &missing));
    try testing.expectError(error.NotSet, expand(arena, "${A}${B}", &fixture.env, &missing));
    try testing.expectEqualStrings("B", missing);
}

test "the config is in the XDG config directory, or below the home directory" {
    var fixture: Fixture = undefined;
    try fixture.init(&.{.{ "HOME", "/home/u" }});
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    try testing.expectEqualStrings("/home/u/.config/jig", try dir(arena, &fixture.env));
    try fixture.env.put("XDG_CONFIG_HOME", "");
    try testing.expectEqualStrings("/home/u/.config/jig", try dir(arena, &fixture.env));
    try fixture.env.put("XDG_CONFIG_HOME", "/cfg");
    try testing.expectEqualStrings("/cfg/jig", try dir(arena, &fixture.env));
    _ = fixture.env.swapRemove("HOME");
    _ = fixture.env.swapRemove("XDG_CONFIG_HOME");
    try testing.expectError(error.NoHome, dir(arena, &fixture.env));
}

test "the secret names are the variables of every token and header, each one time" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const more = [_]File{.{ .providers = &.{
        .{ .name = "local", .url = "http://${HOST}/v1", .token = "${LOCAL_TOKEN}", .headers = &.{.{ .name = "x-key", .value = "a ${KEY} b ${LOCAL_TOKEN} ${open" }} },
        .{ .name = "plain", .url = "http://x/v1" },
    } }};
    const names = try secretNames(arena_state.allocator(), &more);
    try testing.expectEqual(3, names.len);
    try testing.expectEqualStrings("CLOUDFLARE_API_TOKEN", names[0]);
    try testing.expectEqualStrings("LOCAL_TOKEN", names[1]);
    try testing.expectEqualStrings("KEY", names[2]);
}
