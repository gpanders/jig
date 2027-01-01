const std = @import("std");

const vaxis = @import("vaxis");

const handover = @import("../base/handover.zig");
const Latch = @import("../base/Latch.zig");
const paths = @import("../base/paths.zig");
const RetireQueue = @import("../base/ref_counted.zig").RetireQueue;
const compaction = @import("../core/compaction.zig");
const Connection = @import("../core/connection.zig").Connection;
const core_module = @import("../core/core.zig");
const Core = core_module.Core;
const Place = @import("../core/Place.zig");
const extension = @import("../lua/extension.zig");
const http_client = @import("../net/http.zig");
const tls = @import("../net/tls.zig");
const agents = @import("../prompt/agents.zig");
const docs = @import("../prompt/docs.zig");
const FileCache = @import("../prompt/FileCache.zig");
const system_prompt = @import("../prompt/prompt.zig");
const resources = @import("../prompt/resources.zig");
const skills = @import("../prompt/skills.zig");
const meter = @import("../protocol/meter.zig");
const protocol = @import("../protocol/protocol.zig");
const protocol_testing = @import("../protocol/testing.zig");
const auth = @import("../providers/auth.zig");
const catalog = @import("../providers/catalog.zig");
const config = @import("../providers/config.zig");
const fake_provider = @import("../providers/fake.zig");
const models = @import("../providers/models.zig");
const provider_testing = @import("../providers/testing.zig");
const runtime = @import("../runtime/runtime.zig");
const denials = @import("../sandbox/denials.zig");
const sandbox = @import("../sandbox/sandbox.zig");
const shims = @import("../sandbox/shims.zig");
const session_dirs = @import("../session/dirs.zig");
const Journal = @import("../session/Journal.zig");
const helpers = @import("../testing.zig");
const Watchdog = @import("../testing.zig").Watchdog;
const mcp = @import("../tools/mcp.zig");
const Registry = @import("../tools/registry.zig").Registry;
const tools = @import("../tools/tools.zig");
const tui = @import("../tui/tui.zig");
const Fixture = @import("../tui/view/testing.zig").Fixture;
const flags = @import("flags.zig");
const remote = @import("remote.zig");

const StartError = error{
    UnknownModel,
    AmbiguousModel,
    ProviderUnavailable,
};

const fake_model: models.Entry = .{ .name = "fake", .id = "fake", .provider = config.fake_provider, .max_output = 0 };
const fake_transcribe_model: models.Entry = .{
    .name = "fake-transcribe",
    .id = "fake-transcribe",
    .provider = config.fake_provider,
    .shape = .openai_transcriptions,
    .max_output = 0,
};
const fake_models = [_]models.Entry{ fake_model, fake_transcribe_model };

pub fn bootstrapHost(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    cwd: []const u8,
    config_dir: []const u8,
    exe: ?[]const u8,
    docs_dir: ?[]const u8,
    builder: *Registry.Builder,
    defaults: extension.Host.Settings,
    source: ?[]const u8,
    lua_path: ?[]const u8,
) !*extension.Host {
    const lua_host = try extension.Host.create(gpa, io, builder, .{});
    errdefer lua_host.destroy();
    lua_host.cwd = cwd;
    lua_host.environ = env;
    const extensions_dir: ?[]const u8 = paths.extensionsDir(arena, env) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NoHome => null,
    };
    try lua_host.setModuleDirs(if (extensions_dir) |dir| &.{ dir, config_dir } else &.{config_dir});
    try lua_host.setPaths(.{
        .config = config_dir,
        .sessions = session_dirs.root(arena, env) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.NoHome => null,
        },
        .program = exe,
        .docs = docs_dir,
        .data = paths.dataDir(arena, env) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.NoHome => null,
        },
        .state = paths.stateDir(arena, env) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.NoHome => null,
        },
    });
    try lua_host.setSettings(defaults);
    if (source) |text| try lua_host.loadSource(text, "@init.lua");
    if (lua_path) |path| try lua_host.loadFile(arena, path);
    return lua_host;
}

pub fn loadSettings(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    cwd: []const u8,
    problems: *std.Io.Writer,
) !extension.Host.Settings {
    const defaults: extension.Host.Settings = .{
        .providers = config.builtin_providers,
        .auth = &auth.default_sources,
    };

    const config_dir: []const u8 = paths.configDir(arena, env) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NoHome => return defaults,
    };
    const source: []const u8 = source: {
        const init_path = try std.Io.Dir.path.join(arena, &.{ config_dir, "init.lua" });
        break :source std.Io.Dir.cwd().readFileAlloc(
            io,
            init_path,
            arena,
            .limited(16 * 1024 * 1024),
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return defaults,
        };
    };

    var exe_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const exe: ?[]const u8 = if (std.process.executablePath(io, &exe_buffer)) |len|
        exe_buffer[0..len]
    else |_|
        null;
    const docs_dir: ?[]const u8 = if (exe) |program| try docs.dir(arena, io, program) else null;

    var builder: Registry.Builder = try .init(arena);
    const lua_host = try bootstrapHost(
        gpa,
        arena,
        io,
        env,
        cwd,
        config_dir,
        exe,
        docs_dir,
        &builder,
        defaults,
        source,
        null,
    );
    defer lua_host.destroy();

    const settings = try lua_host.finishInit(arena, defaults);
    for (lua_host.notices.items) |notice| {
        try problems.writeAll(notice.text);
        try problems.writeByte('\n');
    }
    try problems.flush();
    return settings;
}

pub const Found = struct { credentials: []const config.Credential, notice: ?[]const u8 = null };

pub fn credentialsFor(
    arena: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    sources: []const auth.Source,
) !Found {
    var notice: ?[]const u8 = null;
    const store: auth.Store = store: {
        const path = auth.filePath(arena, env) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.NoHome => break :store .{},
        };
        break :store auth.load(arena, io, path) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.BadFile => {
                notice = try arena.print("the credential file {s} is not valid; it is not used", .{path});
                break :store .{};
            },
            error.Unreadable => {
                notice = try arena.print("cannot read the credential file {s}", .{path});
                break :store .{};
            },
        };
    };
    const now_ms = std.Io.Clock.real.now(io).toMilliseconds();
    const credentials = try auth.resolve(
        arena,
        io,
        .{ .sources = sources, .store = store, .env = env, .now_ms = now_ms, .defer_commands = true },
    );
    return .{ .credentials = credentials, .notice = notice };
}

pub const SessionEnv = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    limits: ?*sandbox.Sandbox,
    prompt_source: *system_prompt.Source,
    skill_specs: []const []const u8,
    agent_dirs: []const []const u8,
    agent_settings: []const agents.Named,
    spill: ?[]const u8 = null,
    built: std.ArrayList(*Built) = .empty,

    const Built = struct {
        place: Place,
        source: system_prompt.Source,
        kinds: tools.agent.Agents,
        limits: sandbox.Sandbox,
        arena: std.heap.ArenaAllocator,
    };

    pub fn deinit(self: *SessionEnv) void {
        std.debug.assert(self.built.items.len == 0);
        self.built.deinit(self.gpa);
        self.* = undefined;
    }

    pub fn builder(self: *SessionEnv) Place.Builder {
        return .{ .ctx = self, .build = build, .free = free };
    }

    fn dupeStrings(arena: std.mem.Allocator, list: []const []const u8) ![]const []const u8 {
        const out = try arena.alloc([]const u8, list.len);
        for (list, out) |item, *dst| dst.* = try arena.dupe(u8, item);
        return out;
    }

    fn build(ctx: *anyopaque, cwd: []const u8) anyerror!*Place {
        const self: *SessionEnv = @ptrCast(@alignCast(ctx));
        try self.built.ensureUnusedCapacity(self.gpa, 1);
        const built = try self.gpa.create(Built);
        errdefer self.gpa.destroy(built);
        built.arena = .init(self.gpa);
        errdefer built.arena.deinit();
        const arena = built.arena.allocator();

        const owned_cwd = try arena.dupe(u8, cwd);
        var read: std.EnumSet(Core.Problem.Source) = .empty;
        var problems: std.ArrayList(Core.Problem) = .empty;
        const found = try findAgents(arena, self.io, self.environ, owned_cwd, self.agent_dirs, self.agent_settings);
        read.insert(.agents);
        for (found.notices) |text| try problems.append(arena, .{ .source = .agents, .text = text });
        const skill_dirs = try resources.expand(arena, self.environ, owned_cwd, self.skill_specs);
        const skill_found = try skills.find(arena, self.io, self.prompt_source.skill_cache, skill_dirs);
        read.insert(.skills);
        for (skill_found.notices) |text| try problems.append(arena, .{ .source = .skills, .text = text });

        const agents_section = try agents.section(arena, found.definitions);
        const context_files = try dupeStrings(arena, self.prompt_source.context);
        const config_dir = if (self.prompt_source.config_dir) |dir| try arena.dupe(u8, dir) else null;
        const docs_dir = try arena.dupe(u8, self.prompt_source.docs);
        var sandbox_desc: []const u8 = "";
        if (try self.limitsFor(arena, owned_cwd, &problems)) |limits| {
            read.insert(.sandbox_rules);
            built.limits = limits;
            sandbox_desc = try limits.policy.describe(arena);
        }
        var built_source: system_prompt.Source = undefined;
        inline for (comptime std.meta.tags(std.meta.FieldEnum(system_prompt.Source))) |tag| {
            const name = @tagName(tag);
            @field(built_source, name) = switch (tag) {
                .io => self.prompt_source.io,
                .cwd => owned_cwd,
                .config_dir => config_dir,
                .context => context_files,
                .context_cache => self.prompt_source.context_cache,
                .skills => skill_dirs,
                .skill_cache => self.prompt_source.skill_cache,
                .agents => agents_section,
                .docs => docs_dir,
                .sandbox => sandbox_desc,
            };
        }
        built.source = built_source;
        built.kinds = .{ .definitions = found.definitions, .root_agent = found.root };
        built.place = .{
            .cwd = owned_cwd,
            .prompt = &built.source,
            .agents = &built.kinds,
            .read = read,
            .problems = problems.items,
            .sandbox = if (self.limits != null) &built.limits else null,
        };
        self.built.appendAssumeCapacity(built);
        return &built.place;
    }

    fn limitsFor(
        self: *SessionEnv,
        arena: std.mem.Allocator,
        cwd: []const u8,
        problems: *std.ArrayList(Core.Problem),
    ) !?sandbox.Sandbox {
        const base = self.limits orelse return null;
        const base_places = base.places orelse return null;
        var places = base_places;
        places.cwd = cwd;
        places.closed = try dupeStrings(arena, base_places.closed);
        places.sealed = try dupeStrings(arena, base_places.sealed);
        places.readable = if (self.spill) |path| try dupeStrings(arena, &.{path}) else &.{};
        var rules: std.ArrayList([]const u8) = .empty;
        var policy = try sandbox.build(arena, self.io, base.specs, places, &rules);
        for (rules.items) |text| try problems.append(arena, .{ .source = .sandbox_rules, .text = text });
        policy.shims = base.policy.shims;
        policy.blocked_exec = try dupeStrings(arena, base.policy.blocked_exec);
        policy.hidden_sockets = try dupeStrings(arena, base.policy.hidden_sockets);
        var limits = base.*;
        limits.policy = policy;
        limits.cwd = cwd;
        limits.places = places;
        limits.profile = if (base.profile.len > 0) try policy.profile(arena) else "";
        return limits;
    }

    fn free(ctx: *anyopaque, place: *Place) void {
        const self: *SessionEnv = @ptrCast(@alignCast(ctx));
        const built: *Built = @fieldParentPtr("place", place);
        const index = std.mem.findScalar(*Built, self.built.items, built).?;
        _ = self.built.swapRemove(index);
        built.arena.deinit();
        self.gpa.destroy(built);
    }
};

fn confirmFor(ctx: *anyopaque, agent: []const u8, question: []const u8, ends: []const *const Latch) bool {
    const core: *Core = @ptrCast(@alignCast(ctx));
    return core.confirm(agent, question, "Waiting for permission", ends);
}

pub fn isFake(name: []const u8) bool {
    return fake_provider.enabled and models.indexOf((&fake_model)[0..1], name) != null;
}

pub fn entriesFor(arena: std.mem.Allocator, loaded: *const config.Config, name: []const u8) ![]const models.Entry {
    if (!isFake(name) or models.indexOf(loaded.models, name) != null) {
        return loaded.models;
    }
    return std.mem.concat(arena, models.Entry, &.{ loaded.models, &fake_models });
}

pub const Start = struct {
    model: ?usize,
    notice: ?[]const u8 = null,
    /// The requested name matches no model, or more than one.
    unknown: bool = false,
};

pub fn startModel(
    arena: std.mem.Allocator,
    loaded: *const config.Config,
    entries: []const models.Entry,
    name: []const u8,
) !Start {
    if (name.len > 0) {
        return if (findModel(loaded, entries, name)) |index| .{ .model = index } else |err| .{
            .model = firstUsable(loaded, entries),
            .notice = try explainStart(arena, loaded, entries, name, err),
            .unknown = err != error.ProviderUnavailable,
        };
    }
    return .{ .model = firstUsable(loaded, entries) };
}

fn findModel(loaded: *const config.Config, entries: []const models.Entry, name: []const u8) StartError!usize {
    const index = models.indexOf(entries, name) orelse
        return if (models.count(entries, name) > 1) error.AmbiguousModel else error.UnknownModel;
    if (entries[index].shape.kind() != .chat) return error.UnknownModel;
    const provider = entries[index].provider;
    if (!std.mem.eql(u8, provider, config.fake_provider) and loaded.provider(provider) == null) {
        return error.ProviderUnavailable;
    }
    return index;
}

fn firstUsable(loaded: *const config.Config, entries: []const models.Entry) ?usize {
    for (entries, 0..) |entry, index| {
        if (entry.shape.kind() == .chat and !entry.pending and loaded.provider(entry.provider) != null) return index;
    }
    return null;
}

pub fn pendingModel(loaded: *const config.Config, waiting: []const []const u8, name: []const u8) ?models.Entry {
    if (name.len == 0 or models.indexOf(loaded.models, name) != null) return null;
    const max_output = config.default_max_output;
    for (loaded.unavailable) |provider| if (prefixed(name, provider.name)) return null;
    for (loaded.providers) |provider| if (prefixed(name, provider.name)) {
        for (waiting) |candidate| if (std.mem.eql(u8, candidate, provider.name)) {
            const rest = name[provider.name.len + 1 ..];
            return .{ .name = rest, .id = rest, .provider = provider.name, .pending = true, .max_output = max_output };
        };
        return null;
    };
    var found: ?[]const u8 = null;
    for (waiting) |provider| {
        if (loaded.provider(provider) == null) continue;
        if (found != null) return null;
        found = provider;
    }
    return .{
        .name = name,
        .id = name,
        .provider = found orelse return null,
        .pending = true,
        .max_output = max_output,
    };
}

fn prefixed(name: []const u8, provider: []const u8) bool {
    return name.len > provider.len + 1 and std.mem.startsWith(u8, name, provider) and name[provider.len] == '/';
}

fn explainStart(
    arena: std.mem.Allocator,
    loaded: *const config.Config,
    entries: []const models.Entry,
    name: []const u8,
    err: StartError,
) ![]const u8 {
    switch (err) {
        error.UnknownModel => {
            var known: std.ArrayList(u8) = .empty;
            for (entries, 0..) |entry, index| {
                try known.print(arena, "{s}{s}/{s}", .{ if (index == 0) "" else ", ", entry.provider, entry.name });
            }
            return arena.print("unknown model {s}; known models: {s}", .{ name, known.items });
        },
        error.AmbiguousModel => {
            var known: std.ArrayList(u8) = .empty;
            for (entries) |entry| {
                if (!std.mem.eql(u8, entry.name, name)) continue;
                try known.print(
                    arena,
                    "{s}{s}/{s}",
                    .{ if (known.items.len == 0) "" else ", ", entry.provider, entry.name },
                );
            }
            return arena.print("the model {s} is in more than one provider; name one of {s}", .{ name, known.items });
        },
        error.ProviderUnavailable => {
            const provider = entries[models.indexOf(entries, name).?].provider;
            return arena.print("the model {s} cannot be used: the provider {s} is not available: {s}", .{
                name, provider, loaded.whyNot(provider) orelse "the config does not have it",
            });
        },
    }
}

pub fn spillFor(arena: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, id: []const u8) !tools.Context.Spill {
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const sub_path = try std.Io.Dir.path.join(arena, &.{ id, "output" });
    const path = try std.Io.Dir.path.join(arena, &.{ buffer[0..try dir.realPath(io, &buffer)], sub_path });
    return .{ .dir = dir, .sub_path = sub_path, .path = path };
}

pub fn findAgents(
    arena: std.mem.Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    cwd: []const u8,
    dirs: []const []const u8,
    set: []const agents.Named,
) !agents.Found {
    const found = try agents.find(arena, io, try resources.expand(arena, environ, cwd, dirs));
    return agents.resolve(arena, found, set);
}

pub const SandboxInputs = struct {
    cwd: []const u8,
    runtime: ?runtime.Runtime,
    environ: *const std.process.Environ.Map,
    specs: []const sandbox.Spec,
    judge: ?shims.Judge = null,
    sessions_root: ?[]const u8 = null,
    output: ?[]const u8 = null,
};

pub fn sandboxFor(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: std.Io,
    inputs: SandboxInputs,
    problems: *std.ArrayList(Core.Problem),
    shim_set: *?*shims.Shims,
) !?sandbox.Sandbox {
    if (inputs.specs.len == 0) {
        return null;
    }
    var rules: std.ArrayList([]const u8) = .empty;
    const closed: []const []const u8 = if (auth.filePath(
        arena,
        inputs.environ,
    )) |path| try arena.dupe([]const u8, &.{path}) else |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NoHome => &.{},
    };
    var places: sandbox.Places = .{ .cwd = inputs.cwd, .home = inputs.environ.get("HOME"), .closed = closed };
    if (inputs.output) |path| places.readable = try arena.dupe([]const u8, &.{path});
    const base_specs: []const sandbox.Spec = if (inputs.sessions_root) |root| blk: {
        const default_sessions: sandbox.Spec = .{ .read = .{ .allow = try arena.dupe([]const u8, &.{root}) } };
        break :blk try std.mem.concat(arena, sandbox.Spec, &.{ &.{default_sessions}, inputs.specs });
    } else inputs.specs;
    var commands: []const sandbox.Command = &.{};
    for (inputs.specs) |spec| commands = try std.mem.concat(arena, sandbox.Command, &.{ commands, spec.commands });
    if (inputs.runtime) |staged| places.sealed = try arena.dupe([]const u8, &.{std.Io.Dir.path.dirname(staged.root).?});
    var policy = try sandbox.build(arena, io, base_specs, places, &rules);
    for (rules.items) |text| try problems.append(arena, .{ .source = .sandbox_rules, .text = text });
    if (!sandbox.supported) {
        try problems.append(
            arena,
            .{
                .source = .sandbox,
                .kind = .info,
                .text = "this system has no sandbox for commands yet; the limits hold only for read, write and edit",
            },
        );
        return .{ .policy = policy, .cwd = inputs.cwd, .specs = base_specs, .places = places };
    }
    const staged = inputs.runtime.?;
    const calls = try arena.create(sandbox.Calls);
    calls.* = .{};
    if (commands.len > 0) {
        const dir = staged.root;
        const resolved = try resolveShims(
            arena,
            io,
            inputs.cwd,
            inputs.environ.get("PATH") orelse "",
            &policy,
            commands,
            problems,
        );
        const base_policy = try arena.create(sandbox.Policy);
        base_policy.* = policy;
        const initial_rules = try arena.create(shims.Rules);
        initial_rules.* = .{ .commands = commands, .judge = inputs.judge };
        const policies = try arena.create(shims.Policies);
        policies.* = .{
            .io = io,
            .base = base_specs,
            .rules = .init(initial_rules),
            .places = places,
            .root = dir,
            .bin = try std.Io.Dir.path.join(arena, &.{ dir, "bin" }),
            .env = inputs.environ,
            .base_policy = base_policy,
            .calls = calls,
        };
        if (shims.Shims.create(gpa, io, staged, policies.bin, resolved.names, policies.decider())) |set| {
            shim_set.* = set;
            policy.shims = set.bin;
            policy.blocked_exec = resolved.blocked_exec;
        } else |err| {
            try problems.append(
                arena,
                .{
                    .source = .sandbox,
                    .text = try arena.print(
                        "the sandbox commands get no command rules: cannot make their shims in {s}: {t}",
                        .{ dir, err },
                    ),
                },
            );
        }
    }
    policy.hidden_sockets = try arena.dupe([]const u8, &.{staged.root});
    const profile = try policy.profile(arena);
    const watch = denials.Watch.start(gpa, io) catch |err| watch: {
        try problems.append(
            arena,
            .{
                .source = .sandbox,
                .text = try arena.print(
                    "the results of commands do not say what the sandbox denied: cannot read the system log: {t}",
                    .{err},
                ),
            },
        );
        break :watch null;
    };
    return .{
        .policy = policy,
        .cwd = inputs.cwd,
        .specs = base_specs,
        .places = places,
        .launcher = staged.launcher.?,
        .profile = profile,
        .watch = watch,
        .calls = calls,
        .hints = if (shim_set.*) |set| @as(*shims.Policies, @ptrCast(@alignCast(set.decider.ctx))).hints() else null,
    };
}

const ResolvedShims = struct {
    names: []const []const u8,
    blocked_exec: []const []const u8,
};

fn resolvePathOrKeep(
    arena: std.mem.Allocator,
    io: std.Io,
    cwd: []const u8,
    path: []const u8,
) std.mem.Allocator.Error![]const u8 {
    return sandbox.resolve(arena, io, cwd, path) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => path,
    };
}

fn resolveLinkParent(
    arena: std.mem.Allocator,
    io: std.Io,
    cwd: []const u8,
    path: []const u8,
) std.mem.Allocator.Error![]const u8 {
    const dir = std.Io.Dir.path.dirname(path) orelse return path;
    const real_dir = try resolvePathOrKeep(arena, io, cwd, dir);
    return std.Io.Dir.path.join(arena, &.{ real_dir, std.Io.Dir.path.basename(path) });
}

fn resolveShims(
    arena: std.mem.Allocator,
    io: std.Io,
    cwd: []const u8,
    path_env: []const u8,
    policy: *const sandbox.Policy,
    commands: []const sandbox.Command,
    problems: *std.ArrayList(Core.Problem),
) std.mem.Allocator.Error!ResolvedShims {
    var names: std.ArrayList([]const u8) = .empty;
    var blocked: std.ArrayList([]const u8) = .empty;
    for (commands) |command| {
        const matches = try shims.findAll(arena, io, path_env, command.name);
        if (command.decision != .deny) {
            if (matches.len == 0) continue;
            const path = matches[0];
            const link_path = try resolveLinkParent(arena, io, cwd, path);
            const real = try resolvePathOrKeep(arena, io, cwd, path);
            if (policy.allows(.write, link_path) or policy.allows(.write, real)) {
                try problems.append(arena, .{
                    .source = .sandbox,
                    .text = try arena.print(
                        "the sandbox can write {s}, so {s} gets no command rules",
                        .{ if (policy.allows(.write, real)) real else link_path, command.name },
                    ),
                });
                continue;
            }
        }
        try names.append(arena, command.name);
        for (matches) |path| {
            const real = try resolvePathOrKeep(arena, io, cwd, path);
            const duplicate = for (blocked.items) |known| {
                if (std.mem.eql(u8, known, real)) break true;
            } else false;
            if (!duplicate) try blocked.append(arena, real);
        }
    }
    return .{ .names = names.items, .blocked_exec = blocked.items };
}

pub fn commandEnviron(
    arena: std.mem.Allocator,
    env: *const std.process.Environ.Map,
    policy: *const sandbox.Policy,
    bin: ?[]const u8,
) !std.process.Environ {
    const dir = bin orelse return sandbox.environ(arena, env, policy);
    var copy = try env.clone(arena);
    const path = env.get("PATH") orelse "";
    try copy.put("PATH", if (path.len == 0) dir else try arena.print("{s}:{s}", .{ dir, path }));
    return sandbox.environ(arena, &copy, policy);
}

pub const BinaryFingerprint = struct {
    inode: std.Io.File.INode,
    size: u64,
    mtime_ns: i96,

    pub fn capture(io: std.Io, path: []const u8) !BinaryFingerprint {
        const st = try std.Io.Dir.cwd().statFile(io, path, .{});
        return .{
            .inode = st.inode,
            .size = st.size,
            .mtime_ns = st.mtime.nanoseconds,
        };
    }

    pub fn matches(self: BinaryFingerprint, io: std.Io, path: []const u8) bool {
        const current = capture(io, path) catch return false;
        return std.meta.eql(self, current);
    }
};

pub fn processSettingsEqual(a: extension.Host.Settings, b: extension.Host.Settings) bool {
    return deepEql(a.sandbox, b.sandbox) and
        deepEql(a.providers, b.providers) and
        deepEql(a.auth, b.auth) and
        deepEql(a.models, b.models) and
        deepEql(a.transcription.model, b.transcription.model) and
        deepEql(a.mcp, b.mcp);
}

fn deepEql(a: anytype, b: @TypeOf(a)) bool {
    const T = @TypeOf(a);
    if (T == config.Catalog) {
        return std.mem.eql(u8, a.url, b.url) and (a.parse != null) == (b.parse != null);
    }
    if (T == sandbox.Command) {
        return std.mem.eql(u8, a.name, b.name) and (a.decision == .deny) == (b.decision == .deny);
    }
    switch (@typeInfo(T)) {
        .bool, .int, .float, .@"enum", .void => return a == b,
        .optional => {
            if (a == null and b == null) return true;
            if (a == null or b == null) return false;
            return deepEql(a.?, b.?);
        },
        .pointer => |ptr| {
            if (ptr.size == .slice) {
                if (ptr.child == u8) return std.mem.eql(u8, a, b);
                if (a.len != b.len) return false;
                for (a, b) |x, y| if (!deepEql(x, y)) return false;
                return true;
            }
            return a == b;
        },
        .array => {
            for (a, b) |x, y| if (!deepEql(x, y)) return false;
            return true;
        },
        .@"struct" => |info| {
            inline for (info.field_names) |field_name| {
                if (!deepEql(@field(a, field_name), @field(b, field_name))) return false;
            }
            return true;
        },
        .@"union" => |info| {
            const Tag = info.tag_type.?;
            const tag_a: Tag = a;
            const tag_b: Tag = b;
            if (tag_a != tag_b) return false;
            switch (a) {
                inline else => |val_a, tag| {
                    return deepEql(val_a, @field(b, @tagName(tag)));
                },
            }
        },
        else => @compileError("unsupported type in deepEql: " ++ @typeName(T)),
    }
}

pub const Reloader = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    cwd: []const u8,
    config_dir: ?[]const u8,
    init_path: ?[]const u8,
    lua_path: ?[]const u8 = null,
    exe: []const u8,
    docs_dir: ?[]const u8,
    docs_section: []const u8,
    sandbox_section: []const u8,
    defaults: extension.Host.Settings,
    agent_dirs: []const []const u8,
    initial_settings: extension.Host.Settings,
    fingerprint: ?BinaryFingerprint,
    skill_cache: *FileCache,
    context_cache: *FileCache,
    limits: ?*const sandbox.Sandbox = null,
    servers: ?*mcp.Servers = null,
    session_env: *SessionEnv,
    shim_set: ?*shims.Shims = null,
    auth_commands: ?*auth.Commands = null,
    initial_host: ?*extension.Host = null,
    core: ?*Core = null,
    active_gen: ?*Generation = null,
    retired: RetireQueue(*Generation) = .{},

    pub const max_retired_generations: usize = 16;

    const Generation = struct {
        arena: std.heap.ArenaAllocator,
        host: ?*extension.Host = null,
        registry: Registry = undefined,
        prompt_source: system_prompt.Source = undefined,
        agent_kinds: tools.agent.Agents = .{},
        first_place: Place = .{ .cwd = "" },
        shim_rules: shims.Rules = .{},
        skill_specs: []const []const u8 = &.{},
        agent_settings: []const agents.Named = &.{},
        notices: []const protocol.Notice = &.{},

        fn stopHost(self: *Generation) void {
            if (self.host) |h| {
                _ = h.stopBackground(null);
                h.sink = null;
                h.core = .{};
                h.jobs = null;
                h.tool_registry = null;
            }
        }

        fn destroy(self: *Generation, gpa: std.mem.Allocator) void {
            self.first_place.rc.assertUnreferenced();
            if (self.host) |h| {
                self.stopHost();
                h.destroy();
            }
            self.arena.deinit();
            self.* = undefined;
            gpa.destroy(self);
        }
    };

    pub fn hook(self: *Reloader) Core.Reload {
        return .{
            .ctx = self,
            .prepare = prepare,
            .activate = activate,
            .discard = discard,
            .reclaim = reclaim,
        };
    }

    pub fn stop(self: *Reloader) void {
        if (self.active_gen) |gen| gen.stopHost();
        for (self.retired.items.items) |gen| gen.stopHost();
    }

    pub fn deinit(self: *Reloader) void {
        if (self.active_gen) |gen| gen.destroy(self.gpa);
        self.retired.destroyAll(self.gpa, self, destroyRetired);
        self.* = undefined;
    }

    fn readyToReap(self: *Reloader, gen: *Generation) bool {
        const background_idle = if (gen.host) |h| h.backgroundIdle() else true;
        return self.core.?.placeUsers(&gen.first_place) == 0 and background_idle;
    }

    fn destroyRetired(self: *Reloader, gen: *Generation) void {
        gen.destroy(self.gpa);
    }

    fn prepare(ctx: *anyopaque) anyerror!Core.Reload.Prepared {
        const self: *Reloader = @ptrCast(@alignCast(ctx));
        const fp = self.fingerprint orelse return .needs_exec;
        if (!fp.matches(self.io, self.exe)) return .needs_exec;
        const core = self.core orelse return .needs_exec;
        if (self.retired.len() >= max_retired_generations) return .needs_exec;

        try self.retired.ensureSlot(self.gpa);
        const gen = try self.gpa.create(Generation);
        gen.* = .{ .arena = .init(self.gpa) };
        errdefer gen.destroy(self.gpa);
        const arena = gen.arena.allocator();

        const settings = (try self.loadGenerationHost(gen, arena)) orelse {
            gen.destroy(self.gpa);
            return .needs_exec;
        };
        if (!processSettingsEqual(self.initial_settings, settings)) {
            gen.destroy(self.gpa);
            return .needs_exec;
        }
        try self.populateGenerationPrompt(gen, arena, core, settings);

        return .{ .ready = .{
            .token = gen,
            .registry = &gen.registry,
            .first_place = &gen.first_place,
            .vars = if (gen.host) |h| &h.vars else null,
            .caller = if (gen.host) |h| h.caller() else null,
            .compaction = settings.compaction,
            .limits = settings.limits,
            .lua = settings.lua,
            .transcription = settings.transcription,
            .notices = gen.notices,
        } };
    }

    fn loadGenerationHost(
        self: *Reloader,
        gen: *Generation,
        arena: std.mem.Allocator,
    ) anyerror!?extension.Host.Settings {
        const init_source: ?[]const u8 = if (self.init_path) |path| std.Io.Dir.cwd().readFileAlloc(
            self.io,
            path,
            arena,
            .limited(16 * 1024 * 1024),
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.FileNotFound => null,
            else => return null,
        } else null;

        var builder: Registry.Builder = try .init(arena);
        try builder.register(tools.agent.spawn_tool);
        try builder.register(tools.agent.message_tool);
        try builder.register(tools.agent.interrupt_tool);

        var settings = self.defaults;
        if (init_source != null or self.lua_path != null) {
            const lua_host = try bootstrapHost(
                self.gpa,
                arena,
                self.io,
                self.environ,
                self.cwd,
                self.config_dir.?,
                self.exe,
                self.docs_dir,
                &builder,
                self.defaults,
                init_source,
                self.lua_path,
            );
            gen.host = lua_host;
            settings = try lua_host.finishInit(arena, self.defaults);
        }
        gen.registry = builder.registry();
        if (self.servers) |found| gen.registry.dynamic = found.dynamic();
        if (gen.host) |lua_host| lua_host.tool_registry = &gen.registry;
        return settings;
    }

    fn populateGenerationPrompt(
        self: *Reloader,
        gen: *Generation,
        arena: std.mem.Allocator,
        core: *Core,
        settings: extension.Host.Settings,
    ) anyerror!void {
        var notices: std.ArrayList(protocol.Notice) = .empty;
        if (gen.host) |lua_host| for (lua_host.notices.items) |notice| {
            try notices.append(arena, try protocol.Notice.initPlain(
                arena,
                switch (notice.level) {
                    .info => .info,
                    .warning => .warning,
                    .err => .err,
                },
                notice.text,
            ));
        };

        const found_agents = try findAgents(
            arena,
            self.io,
            self.environ,
            self.cwd,
            self.agent_dirs,
            settings.agents,
        );
        for (found_agents.notices) |text| try notices.append(arena, try protocol.Notice.initPlain(arena, .err, text));

        const skill_dirs = try resources.expand(arena, self.environ, self.cwd, settings.resources.skills);
        const found_skills = try skills.find(arena, self.io, self.skill_cache, skill_dirs);
        for (found_skills.notices) |text| try notices.append(arena, try protocol.Notice.initPlain(arena, .err, text));

        gen.prompt_source = .{
            .io = self.io,
            .cwd = self.cwd,
            .config_dir = self.config_dir,
            .context = settings.resources.context,
            .context_cache = self.context_cache,
            .skills = skill_dirs,
            .skill_cache = self.skill_cache,
            .agents = try agents.section(arena, found_agents.definitions),
            .docs = self.docs_section,
            .sandbox = self.sandbox_section,
        };
        gen.agent_kinds.definitions = found_agents.definitions;
        gen.agent_kinds.root_agent = found_agents.root;
        gen.first_place = .{
            .cwd = self.cwd,
            .prompt = &gen.prompt_source,
            .agents = &gen.agent_kinds,
            .sandbox = self.limits,
            .rc = .init(0),
        };
        gen.skill_specs = settings.resources.skills;
        gen.agent_settings = settings.agents;
        gen.shim_rules = .{
            .commands = if (settings.sandbox) |spec| spec.commands else &.{},
            .judge = if (gen.host) |h| h.judge() else null,
        };
        gen.notices = notices.items;

        if (gen.host) |lua_host| {
            lua_host.sink = core.notifier();
            lua_host.core = .from(core);
            lua_host.jobs = core.jobs;
            const sock = try core.socketPath(arena);
            if (sock.len > 0) try lua_host.setPath("socket", sock);
        }
    }

    fn activate(ctx: *anyopaque, token: *anyopaque) void {
        const self: *Reloader = @ptrCast(@alignCast(ctx));
        const gen: *Generation = @ptrCast(@alignCast(token));
        if (self.active_gen) |prev| {
            if (prev.host) |h| _ = h.stopBackground(.zero);
            self.retired.retireAssumeCapacity(prev);
        } else if (self.initial_host) |h| {
            _ = h.stopBackground(.zero);
        }
        self.active_gen = gen;
        if (self.servers) |servers| servers.refreshAllAsync();
        const core = self.core.?;
        {
            const guard = core.places.lock(self.io);
            defer guard.unlock(self.io);
            self.session_env.prompt_source = &gen.prompt_source;
            self.session_env.skill_specs = gen.skill_specs;
            self.session_env.agent_settings = gen.agent_settings;
        }
        if (self.shim_set) |set| {
            const policies: *shims.Policies = @ptrCast(@alignCast(set.decider.ctx));
            policies.swapRules(&gen.shim_rules);
        }
        if (self.auth_commands) |commands| commands.refresh();
        if (gen.host) |h| h.startBackground();
    }

    fn reclaim(ctx: *anyopaque) bool {
        const self: *Reloader = @ptrCast(@alignCast(ctx));
        if (self.shim_set) |set| {
            const policies: *shims.Policies = @ptrCast(@alignCast(set.decider.ctx));
            if (policies.inFlight() > 0) return false;
        }
        if (self.initial_host) |h| if (!h.backgroundIdle()) return false;
        return self.retired.reap(self, readyToReap, destroyRetired);
    }

    fn discard(ctx: *anyopaque, token: *anyopaque) void {
        const self: *Reloader = @ptrCast(@alignCast(ctx));
        const gen: *Generation = @ptrCast(@alignCast(token));
        gen.destroy(self.gpa);
    }
};

pub const Replacer = struct {
    /// The state that a core passes to the core that replaces it.
    pub const State = struct { restart_id: ?u64 };

    env: *const std.process.Environ.Map,
    restart_id: ?u64 = null,
    io: std.Io,
    gpa: std.mem.Allocator,
    exe: []const u8,
    args: []const []const u8,
    end: ?*remote.CoreEnd = null,
    stdio: std.atomic.Value(bool) = .init(false),

    fn hook(self: *Replacer) Core.Restart {
        return .{ .ctx = self, .run = run, .pause = pause, .cancel = cancel };
    }

    fn pause(ctx: *anyopaque) void {
        const self: *Replacer = @ptrCast(@alignCast(ctx));
        if (self.end) |end| end.pauseReading();
    }

    fn cancel(ctx: *anyopaque) void {
        const self: *Replacer = @ptrCast(@alignCast(ctx));
        if (self.end) |end| end.readOn();
    }

    fn run(
        ctx: *anyopaque,
        session_id: []const u8,
        model: ?[]const u8,
        level: protocol.Level,
        restart_id: ?u64,
    ) anyerror {
        const self: *Replacer = @ptrCast(@alignCast(ctx));
        defer if (self.end) |end| end.readOn();
        const selected: ?flags.Selected = if (model) |name| .{ .model = name, .level = level } else null;
        const start: []const []const u8 = if (self.stdio.load(.acquire))
            &.{ self.exe, "serve", "--stdio" }
        else
            &.{ self.exe, "serve" };
        var scratch: std.heap.ArenaAllocator = .init(self.gpa);
        defer scratch.deinit();
        const arena = scratch.allocator();
        const argv = try flags.argsOf(arena, start, self.args, session_id, selected);
        const state: State = .{ .restart_id = restart_id };
        return handover.replace(arena, self.io, .{ .argv = argv, .environ_map = self.env }, state);
    }
};

pub const Catalogs = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    host: ?*extension.Host,
    given: []const config.ProviderEntry,
    merged: []config.ProviderEntry,
    credentials: []const config.Credential,
    model: []const u8 = "",
    states: []State,
    loaded: *const config.Config = undefined,
    auth_commands: ?*auth.Commands = null,
    /// Root certificates shared with other clients. Null loads them for each refresh.
    roots: ?*tls.Roots = null,
    proxies: http_client.Proxies = .{},
    pending: std.ArrayList(models.Entry) = .empty,
    fake: bool = false,
    kept: std.heap.ArenaAllocator,
    global_kept: std.heap.ArenaAllocator,
    bodies_kept: std.heap.ArenaAllocator,
    global_source: ?config.Catalog = null,
    global_path: ?[]const u8 = null,
    global_etag: ?[]const u8 = null,
    global_meta: catalog.Metadata = .{},

    const State = struct {
        index: usize,
        path: ?[]const u8,
        etag: ?[]const u8 = null,
        body: ?[]const u8 = null,
        remote: ?[]const config.Model = null,
        copied: bool = false,
    };

    const timeout: std.Io.Duration = .fromSeconds(30);

    pub fn init(
        self: *Catalogs,
        gpa: std.mem.Allocator,
        arena: std.mem.Allocator,
        io: std.Io,
        env: *const std.process.Environ.Map,
        host: ?*extension.Host,
        settings: *const extension.Host.Settings,
        credentials: []const config.Credential,
        notices: *std.ArrayList(protocol.Notice),
    ) !void {
        self.* = .{
            .gpa = gpa,
            .io = io,
            .env = env,
            .host = host,
            .given = settings.providers,
            .merged = &.{},
            .credentials = credentials,
            .states = &.{},
            .kept = .init(gpa),
            .global_kept = .init(gpa),
            .bodies_kept = .init(gpa),
            .global_source = settings.models.catalog,
        };
        errdefer self.deinit();
        self.merged = try arena.dupe(config.ProviderEntry, settings.providers);
        if (self.global_source) |source| try self.loadGlobal(gpa, arena, io, env, source);
        var states: std.ArrayList(State) = .empty;
        for (self.given, self.merged, 0..) |entry, *merged, index| {
            const source = entry.catalog orelse continue;
            if (try self.loadCachedProvider(arena, io, env, entry, merged, source, index, notices)) |state| {
                try states.append(arena, state);
            }
        }
        self.states = states.items;
        for (self.merged) |*entry| entry.models = try catalog.enrich(
            arena,
            entry.name,
            entry.shape,
            entry.models,
            self.global_meta,
        );
    }

    fn loadCachedProvider(
        self: *Catalogs,
        arena: std.mem.Allocator,
        io: std.Io,
        env: *const std.process.Environ.Map,
        entry: config.ProviderEntry,
        merged: *config.ProviderEntry,
        source: config.Catalog,
        index: usize,
        notices: *std.ArrayList(protocol.Notice),
    ) !?State {
        if (std.mem.findAny(u8, entry.name, "/\\") != null or std.mem.find(u8, entry.name, "..") != null) {
            try notices.append(
                arena,
                try protocol.Notice.initPlain(
                    arena,
                    .err,
                    try arena.print(
                        "the catalog of {s} is not used: the name of its provider cannot name a file",
                        .{entry.name},
                    ),
                ),
            );
            return null;
        }
        var state: State = .{ .index = index, .path = catalog.cachePath(
            arena,
            env,
            entry.name,
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.NoHome => null,
        } };
        if (state.path) |path| {
            var scratch_state: std.heap.ArenaAllocator = .init(self.gpa);
            defer scratch_state.deinit();
            const scratch = scratch_state.allocator();
            if (try catalog.load(scratch, io, path)) |cached| {
                var reason: []const u8 = "";
                if (self.parse(arena, source.parse, entry.shape, cached.body, &reason)) |parsed| {
                    if (parsed.cut) try notices.append(
                        arena,
                        try protocol.Notice.initPlain(arena, .err, try cutText(arena, entry.name)),
                    );
                    state.remote = parsed.list;
                    state.etag = if (cached.etag) |tag| try arena.dupe(u8, tag) else null;
                    if (source.parse != null) state.body = try self.bodies_kept.allocator().dupe(u8, cached.body);
                    state.copied = true;
                    merged.models = try catalog.merge(arena, entry.models, parsed.list);
                } else |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.Invalid => try notices.append(
                        arena,
                        try protocol.Notice.initPlain(
                            arena,
                            .err,
                            try arena.print(
                                "the copy of the catalog of {s} cannot be read: {s}",
                                .{ entry.name, reason },
                            ),
                        ),
                    ),
                }
            }
        }
        return state;
    }

    /// Whether any per-provider catalog or the global metadata catalog needs background refresh.
    pub fn hasWork(self: *const Catalogs) bool {
        return self.states.len > 0 or (self.global_source != null and self.loaded.providers.len > 0);
    }

    /// Reads the copy of the global catalog, if there is one. A copy that
    /// cannot be read is ignored.
    fn loadGlobal(
        self: *Catalogs,
        gpa: std.mem.Allocator,
        arena: std.mem.Allocator,
        io: std.Io,
        env: *const std.process.Environ.Map,
        source: config.Catalog,
    ) error{OutOfMemory}!void {
        self.global_path = catalog.cachePath(arena, env, "models-dev") catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.NoHome => null,
        };
        const path = self.global_path orelse return;
        var scratch_state: std.heap.ArenaAllocator = .init(gpa);
        defer scratch_state.deinit();
        const cached = (try catalog.load(scratch_state.allocator(), io, path)) orelse return;
        var reason: []const u8 = "";
        if (self.parseGlobal(gpa, self.global_kept.allocator(), source, cached.body, &reason)) |meta| {
            self.global_meta = meta;
            self.global_etag = if (cached.etag) |tag| try self.kept.allocator().dupe(u8, tag) else null;
        } else |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Invalid => {},
        }
    }

    fn parseGlobal(
        self: *Catalogs,
        gpa: std.mem.Allocator,
        arena: std.mem.Allocator,
        source: config.Catalog,
        body: []const u8,
        reason: *[]const u8,
    ) error{ Invalid, OutOfMemory }!catalog.Metadata {
        const function = source.parse orelse return catalog.parseModelsDev(gpa, arena, body, reason);
        const host = self.host orelse return catalog.parseModelsDev(gpa, arena, body, reason);
        return catalog.metadataFromModels(arena, try host.parseCatalog(arena, function, body, null, reason));
    }

    /// Frees global catalog metadata and cached response bodies that are only needed during refresh.
    pub fn releaseTransient(self: *Catalogs) void {
        self.global_meta = .{};
        for (self.states) |*state| state.body = null;
        _ = self.global_kept.reset(.free_all);
        _ = self.bodies_kept.reset(.free_all);
    }

    pub fn deinit(self: *Catalogs) void {
        self.bodies_kept.deinit();
        self.global_kept.deinit();
        self.kept.deinit();
        self.* = undefined;
    }

    pub fn waiting(self: *const Catalogs, arena: std.mem.Allocator) ![]const []const u8 {
        var names: std.ArrayList([]const u8) = .empty;
        for (self.states) |state| if (state.remote == null) try names.append(arena, self.given[state.index].name);
        return names.items;
    }

    pub fn addPending(self: *Catalogs, arena: std.mem.Allocator, loaded: *config.Config, name: []const u8) !void {
        const entry = pendingModel(loaded, try self.waiting(arena), name) orelse return;
        try self.pending.append(arena, entry);
        loaded.models = try std.mem.concat(arena, models.Entry, &.{ loaded.models, &.{entry} });
    }

    const Parsed = struct { list: []const config.Model, cut: bool };

    fn parse(
        self: *Catalogs,
        arena: std.mem.Allocator,
        function: ?i32,
        shape: models.Shape,
        body: []const u8,
        reason: *[]const u8,
    ) error{ Invalid, OutOfMemory }!Parsed {
        const list = if (function) |parse_fn| blk: {
            const host = self.host orelse break :blk switch (shape) {
                .gemini => try catalog.parseGemini(arena, body, reason),
                else => try catalog.parseOpenAi(arena, body, reason),
            };
            break :blk try host.parseCatalog(arena, parse_fn, body, self.global_meta, reason);
        } else switch (shape) {
            .gemini => try catalog.parseGemini(arena, body, reason),
            else => try catalog.parseOpenAi(arena, body, reason),
        };
        return .{ .list = list[0..@min(list.len, catalog.max_models)], .cut = list.len > catalog.max_models };
    }

    fn cutText(arena: std.mem.Allocator, name: []const u8) ![]const u8 {
        return arena.print(
            "the catalog of {s} has more than {d} models; jig keeps the first {d}",
            .{ name, catalog.max_models, catalog.max_models },
        );
    }

    fn run(self: *Catalogs, core: *Core) void {
        defer self.releaseTransient();
        var client: http_client.Client = .{
            .allocator = self.gpa,
            .io = self.io,
            .roots = self.roots,
            .proxies = self.proxies,
        };
        defer client.deinit();
        for ([_]bool{ false, true }) |copied| for (self.states) |*state| {
            if (state.copied != copied) continue;
            self.refresh(core, &client, state) catch |err| switch (err) {
                error.Canceled => return,
                error.OutOfMemory => return self.abandon(core, "out of memory"),
            };
        };
        if (self.global_source != null and self.loaded.providers.len > 0) {
            self.refreshGlobal(core, &client) catch |err| switch (err) {
                error.Canceled => return,
                error.OutOfMemory => return self.abandon(core, "out of memory"),
            };
        }
    }

    /// Asks for the global catalog. A failure keeps the copy that jig has and
    /// is not reported, unless a parse function of the user cannot read it.
    fn refreshGlobal(
        self: *Catalogs,
        core: *Core,
        client: *http_client.Client,
    ) error{ OutOfMemory, Canceled }!void {
        const source = self.global_source orelse return;
        var scratch_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer scratch_state.deinit();
        const scratch = scratch_state.allocator();
        const request = config.buildGlobalCatalog(scratch, source, self.env) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return,
        };
        var reason: []const u8 = "";
        const fetched = catalog.fetch(
            client,
            scratch,
            self.io,
            request,
            self.global_etag,
            null,
            timeout,
            &reason,
        ) catch |err| switch (err) {
            error.Failed => return,
            else => |e| return e,
        };
        const got = switch (fetched) {
            .not_modified => return,
            .new => |got| got,
        };
        var next_global: std.heap.ArenaAllocator = .init(self.gpa);
        errdefer next_global.deinit();
        const meta = self.parseGlobal(
            self.gpa,
            next_global.allocator(),
            source,
            got.body,
            &reason,
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Invalid => {
                next_global.deinit();
                if (source.parse == null) return;
                const notify = core.notifier();
                notify.send(
                    notify.ctx,
                    .err,
                    try scratch.print("the model catalog cannot be read: {s}", .{reason}),
                );
                return;
            },
        };
        if (self.global_path) |path| catalog.save(scratch, self.io, path, got) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {},
        };
        var old_global = self.global_kept;
        self.global_kept = next_global;
        self.global_meta = meta;
        old_global.deinit();
        self.global_etag = if (got.etag) |tag| try self.kept.allocator().dupe(u8, tag) else null;
        try self.reparseProviders(core, scratch);
        try self.publish(core, .none);
    }

    fn reparseProviders(
        self: *Catalogs,
        core: *Core,
        scratch: std.mem.Allocator,
    ) error{OutOfMemory}!void {
        const notify = core.notifier();
        for (self.states) |*state| {
            const entry = self.given[state.index];
            const source = entry.catalog orelse continue;
            if (source.parse == null) continue;
            const body = state.body orelse continue;
            var reason: []const u8 = "";
            const parsed = self.parse(
                self.kept.allocator(),
                source.parse,
                entry.shape,
                body,
                &reason,
            ) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Invalid => {
                    notify.send(
                        notify.ctx,
                        .err,
                        try scratch.print("the catalog of {s} cannot be read: {s}", .{ entry.name, reason }),
                    );
                    continue;
                },
            };
            if (parsed.cut) notify.send(notify.ctx, .err, try cutText(scratch, entry.name));
            state.remote = parsed.list;
        }
    }

    fn abandon(self: *Catalogs, core: *Core, reason: []const u8) void {
        const notify = core.notifier();
        var buffer: [256]u8 = undefined;
        {
            self.pending.lockPointers();
            defer self.pending.unlockPointers();
            for (self.pending.items) |entry| {
                notify.send(
                    notify.ctx,
                    .err,
                    std.mem.print(
                        &buffer,
                        "the catalog of {s} could not be fetched: {s}; it has no models yet",
                        .{ entry.provider, reason },
                    ) catch "a catalog could not be fetched",
                );
            }
        }
        // ziglint-ignore: Z026
        self.publish(core, .all) catch {};
    }

    fn refresh(
        self: *Catalogs,
        core: *Core,
        client: *http_client.Client,
        state: *State,
    ) error{ OutOfMemory, Canceled }!void {
        const name = self.given[state.index].name;
        var request = (self.loaded.provider(name) orelse return).catalog.?;
        var scratch_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer scratch_state.deinit();
        const scratch = scratch_state.allocator();
        const notify = core.notifier();
        const first = state.remote == null;
        const after = if (first) "it has no models yet" else "using the copy";
        if (first) core.catalogProgress(.{ .loading = null });
        defer if (first) core.catalogProgress(.idle);

        if (self.auth_commands) |commands| if (commands.find(name)) |pending| {
            const owned = try pending.wait(scratch, self.io);
            switch (owned.result) {
                .token => |tok| if (request.credential_header) |placement| {
                    request.credential = .{
                        .name = placement.name,
                        .value = if (placement.scheme) |scheme|
                            try scratch.print("{s} {s}", .{ scheme, tok })
                        else
                            tok,
                    };
                },
                .problem => return if (first) self.publish(core, .{ .provider = name }) else {},
            }
        };

        var reason: []const u8 = "";
        const fetched = catalog.fetch(
            client,
            scratch,
            self.io,
            request,
            state.etag,
            if (first) .{ .ctx = core, .report = report } else null,
            timeout,
            &reason,
        ) catch |err| switch (err) {
            error.Failed => {
                notify.send(
                    notify.ctx,
                    .err,
                    try scratch.print("the catalog of {s} could not be fetched: {s}; {s}", .{ name, reason, after }),
                );
                return if (first) self.publish(core, .{ .provider = name }) else {};
            },
            else => |e| return e,
        };
        const got = switch (fetched) {
            .not_modified => return,
            .new => |got| got,
        };
        const parsed = self.parse(
            self.kept.allocator(),
            request.parse,
            self.given[state.index].shape,
            got.body,
            &reason,
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Invalid => {
                notify.send(
                    notify.ctx,
                    .err,
                    try scratch.print("the catalog of {s} cannot be read: {s}; {s}", .{ name, reason, after }),
                );
                return if (first) self.publish(core, .{ .provider = name }) else {};
            },
        };
        if (parsed.cut) notify.send(notify.ctx, .err, try cutText(scratch, name));
        state.remote = parsed.list;
        if (request.parse != null) state.body = try self.bodies_kept.allocator().dupe(u8, got.body);
        if (state.path) |path| catalog.save(scratch, self.io, path, got) catch |err| {
            notify.send(
                notify.ctx,
                .err,
                try scratch.print("cannot keep a copy of the catalog of {s}: {t}", .{ name, err }),
            );
        };
        try self.publish(core, .{ .provider = name });
    }

    fn report(ctx: *anyopaque, percent: u8) void {
        const core: *Core = @ptrCast(@alignCast(ctx));
        core.catalogProgress(.{ .loading = percent });
    }

    const Done = union(enum) {
        /// Only the models change.
        none,
        /// The wait for every model of a catalog ends.
        all,
        provider: []const u8,
    };

    fn publish(self: *Catalogs, core: *Core, done: Done) error{OutOfMemory}!void {
        const arena = self.kept.allocator();
        var index: usize = 0;
        while (index < self.pending.items.len) {
            const clear = switch (done) {
                .none => false,
                .all => true,
                .provider => |name| std.mem.eql(u8, self.pending.items[index].provider, name),
            };
            if (clear) _ = self.pending.orderedRemove(index) else index += 1;
        }
        const entries = try arena.dupe(config.ProviderEntry, self.given);
        for (self.states) |state| if (state.remote) |list| {
            entries[state.index].models = try catalog.merge(arena, self.given[state.index].models, list);
        };
        for (entries) |*entry| entry.models = try catalog.enrich(
            arena,
            entry.name,
            entry.shape,
            entry.models,
            self.global_meta,
        );
        const built = try config.build(
            arena,
            .{ .providers = entries, .credentials = self.credentials },
            self.env,
        );
        const list = try std.mem.concat(
            arena,
            models.Entry,
            &.{ built.models, self.pending.items, if (self.fake) &fake_models else &.{} },
        );
        core.replaceModels(list, try models.fullNames(arena, list), self.model);
    }
};

pub const CoreSetup = struct {
    replacer: *Replacer,
    reloader: ?*Reloader = null,
    auth_commands: ?*auth.Commands = null,
    catalogs: ?*Catalogs = null,
    models: []const models.Entry,
    model: ?usize,
    transcription: models.TranscriptionSettings = .{},
    level: protocol.Level,
    providers: []const Core.NamedProvider,
    registry: *const Registry,
    host: ?*extension.Host,
    shim_set: ?*shims.Shims = null,
    runtime: ?runtime.Runtime = null,
    stdio: bool = false,
    problems: []const Core.Problem,
    events: []const protocol.Notice,
    cwd: []const u8,
    sandbox: ?*const sandbox.Sandbox = null,
    environ: std.process.Environ,
    prompt: *const system_prompt.Source,
    session_id: []const u8,
    places: ?Place.Builder = null,
    journal: ?*Journal,
    earlier: *?Journal.Loaded,
    root_cwd: ?[]const u8 = null,
    compaction: compaction.Settings = .{},
    limits: agents.Limits = .{},
    lua: tools.lua.Limits = .{},
    servers: ?*mcp.Servers = null,
    session_dir: ?std.Io.Dir = null,
    spill: ?tools.Context.Spill = null,
    agents: ?*tools.agent.Agents = null,
};

pub fn runCore(init: std.process.Init, options: CoreSetup) !void {
    const io = init.io;
    const policies: ?*shims.Policies = if (options.shim_set) |set| @ptrCast(@alignCast(set.decider.ctx)) else null;
    var jobs: tools.Jobs = .init(init.gpa, io);
    defer jobs.deinit();
    const resume_turn = if (options.earlier.*) |loaded_session| loaded_session.resume_turn else false;
    const core = try Core.init(init.gpa, io, .{
        .environ = options.environ,
        .sandbox = options.sandbox,
        .jobs = &jobs,
        .providers = options.providers,
        .base_prompt = system_prompt.base,
        .prompt = options.prompt,
        .registry = options.registry,
        .agents = options.agents,
        .models = options.models,
        .model = options.model,
        .transcription = options.transcription,
        .chosen_transcription_model = if (options.earlier.*) |loaded_session|
            loaded_session.transcription_model
        else
            null,
        .level = options.level,
        .cwd = options.cwd,
        .session_id = options.session_id,
        .title = if (options.earlier.*) |loaded_session| loaded_session.title orelse "" else "",
        .last_active_ms = if (options.earlier.*) |loaded_session| loaded_session.last_time_ms else 0,
        .places = options.places,
        .journal = options.journal,
        .resumed = options.earlier.* != null,
        .session_dir = options.session_dir,
        .spill = options.spill,
        .history = if (options.earlier.*) |loaded_session| loaded_session.history else .empty,
        .posts = if (options.earlier.*) |loaded_session| loaded_session.posts else &.{},
        .used = if (options.earlier.*) |loaded_session| loaded_session.used else .{},
        .last_request = if (options.earlier.*) |loaded_session| loaded_session.last_request else null,
        .restart = options.replacer.hook(),
        .reload = if (options.reloader) |reloader| reloader.hook() else null,
        .problems = options.problems,
        .events = options.events,
        .vars = if (options.host) |host| &host.vars else null,
        .initial_vars = if (options.earlier.*) |loaded_session| loaded_session.vars else "",
        .initial_agent_vars = if (options.earlier.*) |loaded_session| loaded_session.agent_vars else "",
        .initial_surfaces = if (options.earlier.*) |loaded_session| loaded_session.surfaces else &.{},
        .restart_id = options.replacer.restart_id,
        .restart_jobs = if (options.earlier.*) |loaded_session|
            loaded_session.jobsForRestart(options.replacer.restart_id)
        else
            &.{},
        .caller = if (options.host) |host| host.caller() else null,
        .compaction = options.compaction,
        .limits = options.limits,
        .lua = options.lua,
        .ends_alone = options.stdio,
    });
    if (options.earlier.*) |*loaded_session| {
        loaded_session.history = .empty;
        loaded_session.deinit(init.gpa);
        options.earlier.* = null;
    }
    defer core.deinit();
    if (options.reloader) |reloader| reloader.core = core;
    defer if (options.reloader) |reloader| {
        reloader.core = null;
    };
    if (options.root_cwd) |cwd| core.root.restoreCwd(cwd) catch |err| {
        const text = try init.arena.allocator().print(
            "cannot work in {s}, the last directory of the session: {t}",
            .{ cwd, err },
        );
        core.sendNotice(.err, text);
    };
    defer if (options.host) |host| {
        _ = host.stopBackground(null);
        host.sink = null;
        host.core = .{};
        host.jobs = null;
    };
    defer if (options.reloader) |reloader| reloader.stop();
    if (policies) |found| found.asker = .{ .ctx = core, .ask = confirmFor };
    defer if (policies) |found| {
        found.asker = null;
    };
    if (options.host) |host| {
        host.sink = core.notifier();
        host.core = .from(core);
        host.jobs = &jobs;
    }

    var in_buffer: [4096]u8 = undefined;
    var out_buffer: [4096]u8 = undefined;
    var log_buffer: [256]u8 = undefined;
    var in = std.Io.File.stdin().readerStreaming(io, &in_buffer);
    var out = std.Io.File.stdout().writerStreaming(io, &out_buffer);
    var log = std.Io.File.stderr().writerStreaming(io, &log_buffer);
    var end: remote.CoreEnd = .{ .gpa = init.gpa, .io = io, .out = .init(&out.interface), .log = &log.interface };
    defer end.deinit();
    if (options.stdio) {
        options.replacer.end = &end;
        core.on_ending = end.hangup();
    }

    try core.start();
    defer core.stop();
    if (options.host) |host| host.startBackground();
    defer if (options.host) |host| {
        _ = host.stopBackground(null);
    };
    defer if (options.reloader) |reloader| reloader.stop();
    if (options.servers) |servers| servers.start(core.notifier());
    defer if (options.servers) |servers| servers.stop();
    if (options.auth_commands) |commands| commands.start(authFailure(core));
    var refresh: ?std.Io.Future(
        void,
    ) = if (options.catalogs) |catalogs| io.concurrent(Catalogs.run, .{ catalogs, core }) catch |err| no: {
        catalogs.abandon(core, @errorName(err));
        break :no null;
    } else null;
    defer if (refresh) |*task| task.cancel(io);
    defer if (options.auth_commands) |commands| commands.stop();
    var stdio: ?*Connection = if (options.stdio) try core.connect(end.sink(), end.hangup()) else null;
    defer if (stdio) |link| link.close();
    if (stdio) |link| core.setOwner(link);
    var socket_ui: remote.SocketUi = .{ .core = core };
    const socket: ?*runtime.Socket = if (options.runtime) |runtime_dir| socket: {
        const listen: runtime.Socket.Options = .{
            .decider = if (options.shim_set) |set| set.decider else null,
            .ui = socket_ui.ui(),
        };
        break :socket runtime.Socket.listen(init.gpa, io, runtime_dir.root, listen) catch |err| {
            core.sendNotice(.err, try init.arena.allocator().print("other UIs cannot connect: {t}", .{err}));
            break :socket null;
        };
    } else null;
    defer if (socket) |listening| listening.destroy();
    if (socket != null) if (options.runtime) |runtime_dir| {
        const path = try std.Io.Dir.path.join(init.arena.allocator(), &.{ runtime_dir.root, runtime.socket_name });
        try core.setSocketPath(path);
        if (options.host) |host| try host.setPath("socket", path);
    };

    const link = stdio orelse {
        if (socket == null) return error.NoSocket;
        core.resumeTurn(resume_turn);
        core.ending.waitUncancelable(io);
        return;
    };
    core.resumeTurn(resume_turn);
    try end.serveUntilHangup(&in.interface, link.requests());
    options.replacer.stdio.store(false, .release);
    link.close();
    stdio = null;
    core.ending.waitUncancelable(io);
}

fn authFailure(core: *Core) auth.Commands.Failure {
    return .{ .ctx = core, .report = reportAuthFailure };
}

fn reportAuthFailure(ctx: *anyopaque, provider: []const u8, reason: []const u8) void {
    const core: *Core = @ptrCast(@alignCast(ctx));
    var buffer: [512]u8 = undefined;
    const text = std.mem.print(
        &buffer,
        "the provider {s} is not available: {s}",
        .{ provider, reason },
    ) catch "a provider is not available";
    core.sendNotice(.err, text);
}

test "a restart that cannot start the program lets the core's end read on" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var log: std.Io.Writer.Allocating = .init(testing.allocator);
    defer log.deinit();
    var end: remote.CoreEnd = .{
        .gpa = testing.allocator,
        .io = testing.io,
        .out = .init(&out.writer),
        .log = &log.writer,
    };
    var env: std.process.Environ.Map = .init(arena_state.allocator());
    var replacer: Replacer = .{
        .env = &env,
        .io = testing.io,
        .gpa = testing.allocator,
        .exe = "/nonexistent/jig",
        .args = &.{"jig"},
        .end = &end,
    };

    _ = end.state.swap(testing.io, .{ .direct = .{ .settling = 1 } });
    try testing.expectEqual(error.FileNotFound, Replacer.run(&replacer, "", null, .low, 123));
    try testing.expectEqual(0, arena_state.queryCapacity());
    try testing.expectEqual(remote.CoreEnd.State{ .direct = .open }, end.state.load(testing.io));
}

test "BinaryFingerprint detects unchanged, replaced, modified, and touched files" {
    const io = testing.io;
    var tmp: helpers.TempDir = try .init(io);
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try tmp.dir.writeFile(io, .{ .sub_path = "bin", .data = "version-1" });
    const bin_path = try std.Io.Dir.path.join(arena, &.{ tmp.path(), "bin" });
    const fp: BinaryFingerprint = try .capture(io, bin_path);
    try testing.expect(fp.matches(io, bin_path));

    try tmp.dir.writeFile(io, .{ .sub_path = "bin2", .data = "version-1" });
    try tmp.dir.rename("bin2", tmp.dir, "bin", io);
    try testing.expect(!fp.matches(io, bin_path));

    const fp2: BinaryFingerprint = try .capture(io, bin_path);
    try testing.expect(fp2.matches(io, bin_path));
    try tmp.dir.writeFile(io, .{ .sub_path = "bin", .data = "version-22" });
    try testing.expect(!fp2.matches(io, bin_path));

    const fp3: BinaryFingerprint = try .capture(io, bin_path);
    const touched = try tmp.dir.openFile(io, "bin", .{ .mode = .read_write });
    try touched.setTimestamps(io, .{ .modify_timestamp = .{ .new = .{ .nanoseconds = 1_000_000_000 } } });
    touched.close(io);
    try testing.expect(!fp3.matches(io, bin_path));

    const fp4: BinaryFingerprint = try .capture(io, bin_path);
    try testing.expect(fp4.matches(io, bin_path));
    try tmp.dir.deleteFile(io, "bin");
    try testing.expect(!fp4.matches(io, bin_path));
}

test "processSettingsEqual detects process-level changes and ignores reloadable settings" {
    const a: extension.Host.Settings = .{};
    var b: extension.Host.Settings = .{};
    try testing.expect(processSettingsEqual(a, b));

    b.compaction.reserve = 9999;
    b.limits.agents = 3;
    b.lua.calls = 50;
    b.transcription.language = "en";
    b.transcription.terms = &.{"Jig"};
    b.transcription.prompt = "Terms.";
    try testing.expect(processSettingsEqual(a, b));

    b.transcription.model = .disabled;
    try testing.expect(!processSettingsEqual(a, b));
    b.transcription.model = .auto;
    try testing.expect(processSettingsEqual(a, b));

    b.models.catalog = null;
    try testing.expect(!processSettingsEqual(a, b));
    b.models.catalog = .{ .url = "https://list.example/api.json" };
    try testing.expect(!processSettingsEqual(a, b));
    b.models.catalog = config.default_models_catalog;
    try testing.expect(processSettingsEqual(a, b));

    b.sandbox = .{};
    try testing.expect(!processSettingsEqual(a, b));
    b.sandbox = null;
    try testing.expect(processSettingsEqual(a, b));

    b.mcp = &.{.{ .name = "srv", .transport = .{ .stdio = .{ .command = &.{"echo"} } } }};
    try testing.expect(!processSettingsEqual(a, b));

    var sa: extension.Host.Settings = .{
        .sandbox = .{ .commands = &.{.{ .name = "git", .decision = .{ .function = 1 } }} },
    };
    var sb: extension.Host.Settings = .{
        .sandbox = .{ .commands = &.{.{ .name = "git", .decision = .{ .function = 2 } }} },
    };
    try testing.expect(processSettingsEqual(sa, sb));
    sb.sandbox.?.commands = &.{.{ .name = "git", .decision = .{ .ask = .{} } }};
    try testing.expect(processSettingsEqual(sa, sb));
    sb.sandbox.?.commands = &.{.{ .name = "git", .decision = .{ .deny = "nope" } }};
    try testing.expect(!processSettingsEqual(sa, sb));
    sa.sandbox.?.commands = &.{.{ .name = "git", .decision = .{ .deny = "a" } }};
    try testing.expect(processSettingsEqual(sa, sb));
    sb.sandbox.?.commands = &.{
        .{ .name = "curl", .decision = .{ .deny = "nope" } },
        .{ .name = "git", .decision = .{ .deny = "nope" } },
    };
    try testing.expect(!processSettingsEqual(sa, sb));
}

const Loaded = struct {
    arena_state: std.heap.ArenaAllocator,
    env: std.process.Environ.Map,
    config: config.Config,

    fn init(self: *Loaded, variables: []const [2][]const u8, input: config.Input) !void {
        self.arena_state = .init(testing.allocator);
        self.env = .init(testing.allocator);
        for (variables) |variable| try self.env.put(variable[0], variable[1]);
        self.config = try config.build(self.arena_state.allocator(), input, &self.env);
    }

    fn deinit(self: *Loaded) void {
        self.env.deinit();
        self.arena_state.deinit();
        self.* = undefined;
    }

    fn start(self: *Loaded, name: []const u8) !struct { id: []const u8, notice: []const u8 } {
        const arena = self.arena_state.allocator();
        const entries = try entriesFor(arena, &self.config, name);
        const started = try startModel(arena, &self.config, entries, name);
        return .{ .id = if (started.model) |index| entries[index].id else "", .notice = started.notice orelse "" };
    }
};

test "fake model is enabled only when requested at startup without env vars" {
    var loaded: Loaded = undefined;
    try loaded.init(&.{}, .{ .providers = &.{
        .{ .name = "local", .url = "http://localhost/v1", .models = &.{.{ .name = "small", .id = "s" }} },
    } });
    defer loaded.deinit();
    try testing.expectEqualStrings("fake", (try loaded.start("fake")).id);
    try testing.expectEqual(
        null,
        models.indexOf(try entriesFor(loaded.arena_state.allocator(), &loaded.config, "small"), "fake"),
    );
}

test "unknown model warns with known names and selects first usable model" {
    var loaded: Loaded = undefined;
    try loaded.init(
        &.{},
        .{
            .providers = &.{
                .{
                    .name = "local",
                    .url = "http://localhost/v1",
                    .models = &.{ .{ .name = "a", .id = "a" }, .{ .name = "b", .id = "b" } },
                },
            },
        },
    );
    defer loaded.deinit();
    const started = try loaded.start("gpt");
    try testing.expectEqualStrings("unknown model gpt; known models: local/a, local/b", started.notice);
    try testing.expectEqualStrings("a", started.id);
}

test "missing initial model selects first usable model or none when unavailable" {
    var loaded: Loaded = undefined;
    try loaded.init(&.{}, .{ .providers = &.{
        .{ .name = "away", .url = "https://${AWAY_HOST}/v1", .models = &.{.{ .name = "a", .id = "away-a" }} },
        .{ .name = "local", .url = "http://localhost/v1", .models = &.{.{ .name = "b", .id = "local-b" }} },
    } });
    defer loaded.deinit();
    const started = try loaded.start("");
    try testing.expectEqualStrings("local-b", started.id);
    try testing.expectEqualStrings("", started.notice);

    loaded.config = try config.build(loaded.arena_state.allocator(), .{ .providers = &.{} }, &loaded.env);
    const none = try loaded.start("");
    try testing.expectEqualStrings("", none.id);
    try testing.expectEqualStrings("", none.notice);
}

test "ambiguous short model name lists full names while full name selects it" {
    var loaded: Loaded = undefined;
    try loaded.init(&.{}, .{ .providers = &.{
        .{ .name = "local", .url = "http://localhost/v1", .models = &.{.{ .name = "kimi", .id = "local-kimi" }} },
        .{ .name = "gateway", .url = "http://localhost/v2", .models = &.{.{ .name = "kimi", .id = "gateway-kimi" }} },
    } });
    defer loaded.deinit();
    try testing.expectEqualStrings(
        "the model kimi is in more than one provider; name one of gateway/kimi, local/kimi",
        (try loaded.start("kimi")).notice,
    );
    try testing.expectEqualStrings("local-kimi", (try loaded.start("local/kimi")).id);
    try testing.expectEqualStrings("gateway-kimi", (try loaded.start("gateway/kimi")).id);
}

test "model whose provider lacks env var or key reports why and starts without a model" {
    const hosted: []const config.ProviderEntry = &.{.{
        .name = "hosted",
        .url = "https://llm.example/${HOSTED_ACCOUNT}/v1",
        .models = &.{.{ .name = "big", .id = "hosted-big" }},
    }};
    var loaded: Loaded = undefined;
    try loaded.init(&.{}, .{ .providers = hosted });
    defer loaded.deinit();
    const unset = try loaded.start("hosted/big");
    try testing.expectEqualStrings(
        "the model hosted/big cannot be used: the provider hosted is not available: " ++
            "HOSTED_ACCOUNT is not set",
        unset.notice,
    );
    try testing.expectEqualStrings("", unset.id);

    const arena = loaded.arena_state.allocator();
    loaded.config = try config.build(
        arena,
        .{
            .providers = hosted,
            .credentials = &.{
                .{ .provider = "hosted", .problem = "HOSTED_API_KEY is not set", .missing = true },
            },
        },
        &loaded.env,
    );
    try testing.expectEqualStrings(
        "the model hosted/big cannot be used: the provider hosted is not available: " ++
            "HOSTED_API_KEY is not set",
        (try loaded.start("hosted/big")).notice,
    );

    try loaded.env.put("HOSTED_ACCOUNT", "1");
    loaded.config = try config.build(arena, .{ .providers = hosted }, &loaded.env);
    try testing.expectEqualStrings("hosted-big", (try loaded.start("hosted/big")).id);
}

test "pending catalog model uses placeholder by full name or unique short name" {
    var loaded: Loaded = undefined;
    try loaded.init(&.{}, .{ .providers = &.{
        .{ .name = "gw", .url = "https://gw.example/", .catalog = .{ .url = "models" } },
        .{
            .name = "other",
            .url = "https://other.example/",
            .catalog = .{ .url = "models" },
            .models = &.{.{ .name = "known", .id = "k" }},
        },
        .{ .name = "away", .url = "https://${AWAY_HOST}/", .catalog = .{ .url = "models" } },
    } });
    defer loaded.deinit();
    const waiting = [_][]const u8{ "gw", "away" };
    const late = pendingModel(&loaded.config, &waiting, "gw/org/big").?;
    try testing.expectEqualStrings("org/big", late.name);
    try testing.expectEqualStrings("org/big", late.id);
    try testing.expectEqualStrings("gw", late.provider);
    try testing.expect(late.pending);
    try testing.expectEqualStrings("gw", pendingModel(&loaded.config, &waiting, "big").?.provider);
    try testing.expectEqual(null, pendingModel(&loaded.config, &waiting, "away/big"));
    try testing.expectEqual(null, pendingModel(&loaded.config, &waiting, "other/new"));
    try testing.expectEqual(null, pendingModel(&loaded.config, &waiting, "known"));
    try testing.expectEqual(null, pendingModel(&loaded.config, &.{ "gw", "other" }, "big"));
    try testing.expectEqual(null, pendingModel(&loaded.config, &.{"gw"}, ""));
}

test "fetched catalog updates running agent and caches copy for next start" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    try env.put("XDG_CACHE_HOME", try tmp.dir.realPathFileAlloc(testing.io, ".", arena));
    const body = "{\"data\":[{\"id\":\"m1\"}]}";
    var server: catalog.TestServer = undefined;
    try server.start(
        testing.io,
        std.fmt.comptimePrint(
            "HTTP/1.1 200 OK\r\netag: \"v1\"\r\ncontent-length: {d}\r\nconnection: close\r\n\r\n{s}",
            .{ body.len, body },
        ),
    );
    defer server.deinit();
    const settings: extension.Host.Settings = .{
        .providers = &.{.{ .name = "mock", .url = server.url(), .catalog = .{ .url = "models" } }},
        .models = .{ .catalog = null },
    };
    var notices: std.ArrayList(protocol.Notice) = .empty;

    var catalogs: Catalogs = undefined;
    try catalogs.init(testing.allocator, arena, testing.io, &env, null, &settings, &.{}, &notices);
    defer catalogs.deinit();
    catalogs.model = "mock/m1";
    var loaded = try config.build(arena, .{ .providers = catalogs.merged }, &env);
    catalogs.loaded = &loaded;
    try catalogs.addPending(arena, &loaded, "mock/m1");
    try testing.expect(loaded.models[0].pending);

    var script: provider_testing.Scripted = .init(testing.io, &.{});
    defer script.deinit();
    const core = try Core.init(testing.allocator, testing.io, .{
        .environ = .empty,
        .providers = &.{.{ .name = "mock", .provider = script.asProvider() }},
        .registry = &.empty,
        .base_prompt = "",
        .models = loaded.models,
        .model = 0,
        .cwd = "/work",
    });
    defer core.deinit();
    try core.start();
    catalogs.run(core);
    try testing.expectStringStartsWith(try server.received(), "GET /v1/models HTTP/1.1\r\n");
    var tries: usize = 0;
    while (core.choose("", "mock/m1", null)) |_| break else |_| {
        tries += 1;
        if (tries == 500) return error.Timeout;
        try testing.io.sleep(.fromMilliseconds(10), .awake);
    }

    var again: Catalogs = undefined;
    try again.init(testing.allocator, arena, testing.io, &env, null, &settings, &.{}, &notices);
    defer again.deinit();
    try testing.expectEqualStrings("m1", again.merged[0].models[0].id);
    try testing.expectEqualStrings("\"v1\"", again.states[0].etag.?);
    try testing.expectEqual(0, notices.items.len);
}

const CatalogTest = struct {
    io: std.Io,
    tmp: testing.TmpDir,
    arena_state: std.heap.ArenaAllocator,
    env: std.process.Environ.Map,
    server: catalog.TestServer,
    settings: extension.Host.Settings,
    notices: std.ArrayList(protocol.Notice) = .empty,
    catalogs: Catalogs,
    loaded: config.Config,
    script: provider_testing.Scripted,
    log: protocol_testing.EventLog(protocol.Message),
    core: *Core,
    link: *Connection = undefined,

    const given = [_]config.Model{.{ .name = "s1", .id = "s1" }};

    fn init(self: *CatalogTest, io: std.Io, response: []const u8, copy: ?catalog.Cached) !void {
        self.io = io;
        self.tmp = testing.tmpDir(.{});
        self.arena_state = .init(testing.allocator);
        const arena = self.arena_state.allocator();
        self.env = .init(testing.allocator);
        try self.env.put("XDG_CACHE_HOME", try self.tmp.dir.realPathFileAlloc(self.io, ".", arena));
        if (copy) |cached| try catalog.save(arena, self.io, try catalog.cachePath(arena, &self.env, "mock"), cached);
        try self.server.start(io, response);
        self.settings = .{
            .providers = try arena.dupe(
                config.ProviderEntry,
                &.{.{ .name = "mock", .url = self.server.url(), .catalog = .{ .url = "models" }, .models = &given }},
            ),
            .models = .{ .catalog = null },
        };
        self.notices = .empty;
        try self.catalogs.init(
            testing.allocator,
            arena,
            self.io,
            &self.env,
            null,
            &self.settings,
            &.{},
            &self.notices,
        );
        self.catalogs.model = "mock/s1";
        self.loaded = try config.build(arena, .{ .providers = self.catalogs.merged }, &self.env);
        self.catalogs.loaded = &self.loaded;
        const name = if (copy == null) "mock/late" else "mock/s1";
        try self.catalogs.addPending(arena, &self.loaded, name);
        self.script = .init(self.io, &.{});
        self.log = .{ .io = self.io, .skip = protocol_testing.isState };
        self.core = try Core.init(testing.allocator, self.io, .{
            .environ = .empty,
            .providers = &.{.{ .name = "mock", .provider = self.script.asProvider() }},
            .registry = &.empty,
            .base_prompt = "",
            .models = self.loaded.models,
            .model = models.indexOf(self.loaded.models, name).?,
            .cwd = "/work",
        });
        try self.core.start();
        self.link = try self.core.connect(self.log.deliveries(), null);
        const root = try testing.allocator.dupe(u8, self.core.id);
        _ = self.link.requests().send(.{ .id = 0, .method = .{ .subscribe = .{ .agent = root } } });
        const rep = try testing.allocator.dupe(u8, self.core.id);
        _ = self.link.requests().send(.{ .id = 1, .method = .{ .replay = .{ .agent = rep } } });
        try self.log.waitFor(.replay_ended, 1);
    }

    fn deinit(self: *CatalogTest) void {
        self.link.close();
        self.core.deinit();
        self.log.deinit();
        self.script.deinit();
        self.catalogs.deinit();
        self.server.deinit();
        self.env.deinit();
        self.arena_state.deinit();
        self.tmp.cleanup();
        self.* = undefined;
    }

    fn noticesAfterRun(self: *CatalogTest, count: usize) ![]const []const u8 {
        self.catalogs.run(self.core);
        if (count == 0) try self.io.sleep(.fromMilliseconds(50), .awake) else try self.log.waitFor(.notice, count);
        self.log.collect();
        var texts: std.ArrayList([]const u8) = .empty;
        for (self.log.events.items) |event| if (event == .notice) try texts.append(
            self.arena_state.allocator(),
            event.notice.text(),
        );
        return texts.items;
    }
};

const failing_head = "HTTP/1.1 500 Internal Server Error\r\ncontent-length: 0\r\nconnection: close\r\n\r\n";
const listed_copy: catalog.Cached = .{ .body = "{\"data\":[{\"id\":\"m1\"}]}", .etag = "\"v1\"" };

test "failed catalog fetch clears pending wait or falls back to cached copy" {
    {
        var t: CatalogTest = undefined;
        try t.init(testing.io, failing_head, null);
        defer t.deinit();
        const texts = try t.noticesAfterRun(2);
        try testing.expectEqualStrings(
            "the catalog of mock could not be fetched: HTTP 500; it has no models yet",
            texts[0],
        );
        try testing.expectEqualStrings("the model mock/late is not known any more; using mock/s1", texts[1]);
        try testing.expectEqualStrings("mock/s1", t.core.current("").model);
    }
    {
        var t: CatalogTest = undefined;
        try t.init(testing.io, failing_head, listed_copy);
        defer t.deinit();
        const texts = try t.noticesAfterRun(1);
        try testing.expectEqual(1, texts.len);
        try testing.expectEqualStrings("the catalog of mock could not be fetched: HTTP 500; using the copy", texts[0]);
        try t.core.choose("", "mock/m1", null);
    }
}

test "a catalog whose body cannot be read, or a 304 without a copy, ends the wait for its model" {
    {
        var t: CatalogTest = undefined;
        try t.init(testing.io, "HTTP/1.1 200 OK\r\ncontent-length: 8\r\nconnection: close\r\n\r\nnot json", null);
        defer t.deinit();
        const texts = try t.noticesAfterRun(2);
        try testing.expectEqualStrings(
            "the catalog of mock cannot be read: it is not a list of models in the OpenAI form; it has no models yet",
            texts[0],
        );
    }
    {
        var t: CatalogTest = undefined;
        try t.init(testing.io, "HTTP/1.1 304 Not Modified\r\nconnection: close\r\n\r\n", null);
        defer t.deinit();
        const texts = try t.noticesAfterRun(2);
        try testing.expectEqualStrings(
            "the catalog of mock could not be fetched: HTTP 304 without a copy; it has no models yet",
            texts[0],
        );
        try testing.expectEqualStrings("mock/s1", t.core.current("").model);
    }
}

test "a catalog whose copy is current changes nothing" {
    var t: CatalogTest = undefined;
    try t.init(testing.io, "HTTP/1.1 304 Not Modified\r\nconnection: close\r\n\r\n", listed_copy);
    defer t.deinit();
    try testing.expectEqual(0, (try t.noticesAfterRun(0)).len);
    try testing.expect(std.mem.find(u8, try t.server.received(), "\r\nif-none-match: \"v1\"\r\n") != null);
    try testing.expectEqual(0, t.log.count(.models));
    try t.core.choose("", "mock/m1", null);
}

test "catalog refresh waits for async auth command and clears pending wait on auth failure" {
    {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var env: std.process.Environ.Map = .init(testing.allocator);
        defer env.deinit();
        try env.put("XDG_CACHE_HOME", try tmp.dir.realPathFileAlloc(testing.io, ".", arena));
        try env.put("PATH", "/usr/bin:/bin");

        var server: catalog.TestServer = undefined;
        const body = "{\"data\":[{\"id\":\"m1\"}]}";
        const reply = try arena.print(
            "HTTP/1.1 200 OK\r\ncontent-length: {d}\r\nconnection: close\r\n\r\n{s}",
            .{ body.len, body },
        );
        try server.start(testing.io, reply);
        defer server.deinit();

        const auth_sources = [_]auth.Source{.{ .provider = "mock", .command = &.{ "printf", "cmd-secret\\n" } }};
        const credentials = try auth.resolve(arena, testing.io, .{
            .sources = &auth_sources,
            .env = &env,
            .now_ms = 0,
            .defer_commands = true,
        });
        const settings: extension.Host.Settings = .{
            .providers = &.{.{ .name = "mock", .url = server.url(), .catalog = .{ .url = "models" } }},
            .auth = &auth_sources,
            .models = .{ .catalog = null },
        };
        var notices: std.ArrayList(protocol.Notice) = .empty;
        var catalogs: Catalogs = undefined;
        try catalogs.init(testing.allocator, arena, testing.io, &env, null, &settings, credentials, &notices);
        defer catalogs.deinit();
        catalogs.model = "mock/m1";
        var loaded = try config.build(arena, .{ .providers = catalogs.merged, .credentials = credentials }, &env);
        catalogs.loaded = &loaded;
        try catalogs.addPending(arena, &loaded, "mock/m1");

        var commands: auth.Commands = try .init(
            testing.allocator,
            testing.io,
            &env,
            &auth_sources,
            loaded.providers,
            .fromSeconds(5),
        );
        defer commands.deinit();
        catalogs.auth_commands = &commands;

        var script: provider_testing.Scripted = .init(testing.io, &.{});
        defer script.deinit();
        const core = try Core.init(testing.allocator, testing.io, .{
            .environ = .empty,
            .providers = &.{.{ .name = "mock", .provider = script.asProvider() }},
            .registry = &.empty,
            .base_prompt = "",
            .models = loaded.models,
            .model = 0,
            .cwd = "/work",
        });
        defer core.deinit();
        var log: protocol_testing.EventLog(protocol.Message) = .{ .io = testing.io, .skip = protocol_testing.isState };
        defer log.deinit();
        try core.start();
        defer core.stop();
        const link = try core.connect(log.deliveries(), null);
        defer link.close();
        _ = link.requests().send(.{ .id = 0, .method = .{ .subscribe = .{
            .agent = try testing.allocator.dupe(u8, core.id),
        } } });
        try log.waitFor(.response, 1);
        commands.start(authFailure(core));
        defer commands.stop();

        catalogs.run(core);
        try log.waitFor(.models, 1);
        const received = try server.received();
        try testing.expect(std.mem.find(u8, received, "\r\nauthorization: Bearer cmd-secret\r\n") != null);
        try core.choose("", "mock/m1", null);
    }

    {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var env: std.process.Environ.Map = .init(testing.allocator);
        defer env.deinit();
        try env.put("XDG_CACHE_HOME", try tmp.dir.realPathFileAlloc(testing.io, ".", arena));
        try env.put("PATH", "/usr/bin:/bin");

        const auth_sources = [_]auth.Source{.{
            .provider = "mock",
            .command = &.{ "/bin/sh", "-c", "echo 'bad key' >&2; exit 2" },
        }};
        const credentials = try auth.resolve(arena, testing.io, .{
            .sources = &auth_sources,
            .env = &env,
            .now_ms = 0,
            .defer_commands = true,
        });
        const given = [_]config.Model{.{ .name = "s1", .id = "s1" }};
        const settings: extension.Host.Settings = .{
            .providers = &.{.{
                .name = "mock",
                .url = "http://127.0.0.1:1/",
                .catalog = .{ .url = "models" },
                .models = &given,
            }},
            .auth = &auth_sources,
            .models = .{ .catalog = null },
        };
        var notices: std.ArrayList(protocol.Notice) = .empty;
        var catalogs: Catalogs = undefined;
        try catalogs.init(testing.allocator, arena, testing.io, &env, null, &settings, credentials, &notices);
        defer catalogs.deinit();
        catalogs.model = "mock/s1";
        var loaded = try config.build(arena, .{ .providers = catalogs.merged, .credentials = credentials }, &env);
        catalogs.loaded = &loaded;
        try catalogs.addPending(arena, &loaded, "mock/m1");

        var commands: auth.Commands = try .init(
            testing.allocator,
            testing.io,
            &env,
            &auth_sources,
            loaded.providers,
            .fromSeconds(5),
        );
        defer commands.deinit();
        catalogs.auth_commands = &commands;

        var script: provider_testing.Scripted = .init(testing.io, &.{});
        defer script.deinit();
        const core = try Core.init(testing.allocator, testing.io, .{
            .environ = .empty,
            .providers = &.{.{ .name = "mock", .provider = script.asProvider() }},
            .registry = &.empty,
            .base_prompt = "",
            .models = loaded.models,
            .model = 1,
            .cwd = "/work",
        });
        defer core.deinit();
        var log: protocol_testing.EventLog(protocol.Message) = .{ .io = testing.io, .skip = protocol_testing.isState };
        defer log.deinit();
        try core.start();
        defer core.stop();
        const link = try core.connect(log.deliveries(), null);
        defer link.close();
        _ = link.requests().send(.{ .id = 0, .method = .{ .subscribe = .{
            .agent = try testing.allocator.dupe(u8, core.id),
        } } });
        try log.waitFor(.response, 1);

        commands.start(authFailure(core));
        defer commands.stop();
        catalogs.run(core);
        try log.waitFor(.models, 1);
        try testing.expectEqualStrings("mock/s1", core.current("").model);
        try testing.expectEqual(0, catalogs.pending.items.len);
        try log.waitFor(.notice, 1);
    }
}

test "a catalog keeps at most its first models, with a notice" {
    var t: CatalogTest = undefined;
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(testing.allocator);
    try body.appendSlice(testing.allocator, "{\"data\":[");
    for (0..catalog.max_models + 10) |index| try body.print(
        testing.allocator,
        "{s}{{\"id\":\"m{d}\"}}",
        .{ if (index == 0) "" else ",", index },
    );
    try body.appendSlice(testing.allocator, "]}");
    try t.init(testing.io, failing_head, .{ .body = body.items });
    defer t.deinit();
    try testing.expectEqualStrings(
        "the catalog of mock has more than 4096 models; jig keeps the first 4096",
        t.notices.items[0].text(),
    );
    try testing.expectEqual(catalog.max_models + 1, t.catalogs.merged[0].models.len);
}

test "a provider whose name would leave the directory of the copies gets no catalog" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    try env.put("XDG_CACHE_HOME", "/cache");
    const settings: extension.Host.Settings = .{
        .providers = &.{
            .{ .name = "../up", .url = "https://up.example/", .catalog = .{ .url = "models" } },
            .{ .name = "a\\b", .url = "https://ab.example/", .catalog = .{ .url = "models" } },
        },
        .models = .{ .catalog = null },
    };
    var notices: std.ArrayList(protocol.Notice) = .empty;
    var catalogs: Catalogs = undefined;
    try catalogs.init(testing.allocator, arena, testing.io, &env, null, &settings, &.{}, &notices);
    defer catalogs.deinit();
    try testing.expectEqual(0, catalogs.states.len);
    try testing.expectEqual(2, notices.items.len);
    try testing.expectEqualStrings(
        "the catalog of ../up is not used: the name of its provider cannot name a file",
        notices.items[0].text(),
    );
}

const listed_models = "{\"data\":[{\"id\":\"m1\"}]}";
const dev_models = "{\"mock\":{\"models\":{\"m1\":{\"limit\":{\"context\":1000,\"output\":100}," ++
    "\"cost\":{\"input\":1,\"output\":2},\"reasoning\":true}}}}";

fn okReply(comptime body: []const u8, comptime etag: []const u8) []const u8 {
    return std.fmt.comptimePrint(
        "HTTP/1.1 200 OK\r\n{s}content-length: {d}\r\nconnection: close\r\n\r\n{s}",
        .{ etag, body.len, body },
    );
}

/// A provider that lists its models and a global catalog, each on its own
/// server.
const GlobalTest = struct {
    tmp: testing.TmpDir,
    arena_state: std.heap.ArenaAllocator,
    env: std.process.Environ.Map,
    provider_server: catalog.TestServer,
    global_server: catalog.TestServer,
    settings: extension.Host.Settings,
    notices: std.ArrayList(protocol.Notice) = .empty,
    catalogs: Catalogs,
    loaded: config.Config,
    script: provider_testing.Scripted,
    log: protocol_testing.EventLog(protocol.Message),
    core: *Core,
    link: *Connection,

    fn init(
        self: *GlobalTest,
        io: std.Io,
        provider_response: []const u8,
        global_response: []const u8,
        copy: ?catalog.Cached,
    ) !void {
        self.tmp = testing.tmpDir(.{});
        self.arena_state = .init(testing.allocator);
        self.notices = .empty;
        const arena = self.arena_state.allocator();
        self.env = .init(testing.allocator);
        try self.env.put("XDG_CACHE_HOME", try self.tmp.dir.realPathFileAlloc(io, ".", arena));
        if (copy) |cached| try catalog.save(
            arena,
            io,
            try catalog.cachePath(arena, &self.env, "models-dev"),
            cached,
        );
        try self.provider_server.start(io, provider_response);
        try self.global_server.start(io, global_response);
        self.settings = .{
            .providers = try arena.dupe(config.ProviderEntry, &.{.{
                .name = "mock",
                .shape = .anthropic_messages,
                .url = self.provider_server.url(),
                .catalog = .{ .url = "models" },
            }}),
            .models = .{ .catalog = .{ .url = self.global_server.url() } },
        };
        try self.catalogs.init(
            testing.allocator,
            arena,
            io,
            &self.env,
            null,
            &self.settings,
            &.{},
            &self.notices,
        );
        self.catalogs.model = "mock/m1";
        self.loaded = try config.build(arena, .{ .providers = self.catalogs.merged }, &self.env);
        self.catalogs.loaded = &self.loaded;
        try self.catalogs.addPending(arena, &self.loaded, "mock/m1");
        self.script = .init(io, &.{});
        self.log = .{ .io = io, .skip = protocol_testing.isState };
        self.core = try Core.init(testing.allocator, io, .{
            .environ = .empty,
            .providers = &.{.{ .name = "mock", .provider = self.script.asProvider() }},
            .registry = &.empty,
            .base_prompt = "",
            .models = self.loaded.models,
            .model = 0,
            .cwd = "/work",
        });
        try self.core.start();
        self.link = try self.core.connect(self.log.deliveries(), null);
        const root = try testing.allocator.dupe(u8, self.core.id);
        _ = self.link.requests().send(.{ .id = 0, .method = .{ .subscribe = .{ .agent = root } } });
        try self.log.waitFor(.response, 1);
    }

    fn deinit(self: *GlobalTest) void {
        self.link.close();
        self.core.stop();
        self.core.deinit();
        self.log.deinit();
        self.script.deinit();
        self.catalogs.deinit();
        self.global_server.deinit();
        self.provider_server.deinit();
        self.env.deinit();
        self.arena_state.deinit();
        self.tmp.cleanup();
        self.* = undefined;
    }

    fn allocator(self: *GlobalTest) std.mem.Allocator {
        return self.arena_state.allocator();
    }

    fn chosen(self: *GlobalTest) *const models.Entry {
        const session = self.core.sessionWith("") orelse unreachable;
        return (self.core.chosen(session) orelse unreachable).entry;
    }
};

test "the provider catalog and the global catalog fill missing model metadata" {
    var t: GlobalTest = undefined;
    try t.init(testing.io, okReply(listed_models, ""), okReply(dev_models, "etag: \"v1\"\r\n"), null);
    defer t.deinit();
    t.catalogs.run(t.core);
    try t.log.waitFor(.models, 2);
    const entry = t.chosen();
    try testing.expectEqual(1000, entry.context_window);
    try testing.expectEqual(100, entry.max_output);
    try testing.expectEqual(meter.Cost{ .input = 1, .output = 2 }, entry.cost.?);
    try testing.expectEqualStrings("high", entry.levels.get(.high).?);
    try testing.expectEqual(0, t.notices.items.len);
    const path = try catalog.cachePath(t.allocator(), &t.env, "models-dev");
    try testing.expectEqualStrings(
        dev_models,
        try std.Io.Dir.cwd().readFileAlloc(testing.io, path, t.allocator(), .limited(1024)),
    );
    try t.core.choose("", "mock/m1", null);
}

test "a global catalog that is current changes nothing and sends its etag" {
    var t: GlobalTest = undefined;
    try t.init(
        testing.io,
        okReply(listed_models, ""),
        "HTTP/1.1 304 Not Modified\r\nconnection: close\r\n\r\n",
        .{ .body = dev_models, .etag = "\"v1\"" },
    );
    defer t.deinit();
    t.catalogs.run(t.core);
    try t.log.waitFor(.models, 1);
    try testing.expect(std.mem.find(u8, try t.global_server.received(), "\r\nif-none-match: \"v1\"\r\n") != null);
    try testing.expectEqual(1000, t.chosen().context_window);
    try testing.expectEqual(0, t.notices.items.len);
    try testing.expectEqual(1, t.log.count(.models));
}

test "a global catalog that fails is silent and keeps the models usable" {
    var t: GlobalTest = undefined;
    try t.init(testing.io, okReply(listed_models, ""), failing_head, null);
    defer t.deinit();
    t.catalogs.run(t.core);
    try t.log.waitFor(.models, 1);
    try t.core.choose("", "mock/m1", null);
    try t.log.waitFor(.selection, 2);
    t.log.collect();
    try testing.expectEqual(0, t.log.count(.notice));
    try testing.expectEqual(0, t.chosen().context_window);
}

test "a global catalog refreshes static-only providers and reports hasWork" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    try env.put("XDG_CACHE_HOME", try tmp.dir.realPathFileAlloc(testing.io, ".", arena));
    var global_server: catalog.TestServer = undefined;
    try global_server.start(testing.io, okReply(dev_models, "etag: \"v2\"\r\n"));
    defer global_server.deinit();

    const settings: extension.Host.Settings = .{
        .providers = &.{.{
            .name = "mock",
            .url = "http://127.0.0.1:1/v1",
            .models = &.{.{ .name = "m1", .id = "m1" }},
        }},
        .models = .{ .catalog = .{ .url = global_server.url() } },
    };
    var notices: std.ArrayList(protocol.Notice) = .empty;
    var catalogs: Catalogs = undefined;
    try catalogs.init(testing.allocator, arena, testing.io, &env, null, &settings, &.{}, &notices);
    defer catalogs.deinit();
    catalogs.model = "mock/m1";
    var loaded = try config.build(arena, .{ .providers = catalogs.merged }, &env);
    catalogs.loaded = &loaded;
    try testing.expectEqual(0, catalogs.states.len);
    try testing.expect(catalogs.hasWork());

    var script: provider_testing.Scripted = .init(testing.io, &.{});
    defer script.deinit();
    const core = try Core.init(testing.allocator, testing.io, .{
        .environ = .empty,
        .providers = &.{.{ .name = "mock", .provider = script.asProvider() }},
        .registry = &.empty,
        .base_prompt = "",
        .models = loaded.models,
        .model = 0,
        .cwd = "/work",
    });
    defer core.deinit();
    try core.start();
    defer core.stop();
    var log: protocol_testing.EventLog(protocol.Message) = .{ .io = testing.io, .skip = protocol_testing.isState };
    defer log.deinit();
    const link = try core.connect(log.deliveries(), null);
    defer link.close();
    const root = try testing.allocator.dupe(u8, core.id);
    _ = link.requests().send(.{ .id = 0, .method = .{ .subscribe = .{ .agent = root } } });
    try log.waitFor(.response, 1);

    catalogs.run(core);
    try log.waitFor(.models, 1);
    const session = core.sessionWith("") orelse unreachable;
    const entry = (core.chosen(session) orelse unreachable).entry;
    try testing.expectEqual(1000, entry.context_window);
    try testing.expectEqualStrings("\"v2\"", catalogs.global_etag.?);
    try testing.expectEqual(0, catalogs.global_meta.entries.len);
}

test "a corrupt global cache drops its etag and a failing custom parse emits a notice" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    try env.put("XDG_CACHE_HOME", try tmp.dir.realPathFileAlloc(testing.io, ".", arena));
    const cache_path = try catalog.cachePath(arena, &env, "models-dev");
    try catalog.save(arena, testing.io, cache_path, .{ .body = "not json", .etag = "\"stale\"" });

    var global_server: catalog.TestServer = undefined;
    try global_server.start(testing.io, okReply("{\"models\":[]}", "etag: \"v2\"\r\n"));
    defer global_server.deinit();

    var builder: Registry.Builder = .{ .arena = arena };
    const host = try extension.Host.create(testing.allocator, testing.io, &builder, .{});
    defer host.destroy();
    const defaults: extension.Host.Settings = .{
        .providers = &.{.{
            .name = "mock",
            .url = "http://127.0.0.1:1/v1",
            .models = &.{.{ .name = "m1", .id = "m1" }},
        }},
    };
    try host.setSettings(defaults);
    const script_code = try arena.print(
        "jig.models.catalog = {{ url = \"{s}\", parse = function(_) error(\"bad format\") end }}",
        .{global_server.url()},
    );
    try host.loadSource(script_code, "@init.lua");
    const settings = try host.readSettings(arena, defaults);

    var notices: std.ArrayList(protocol.Notice) = .empty;
    var catalogs: Catalogs = undefined;
    try catalogs.init(testing.allocator, arena, testing.io, &env, host, &settings, &.{}, &notices);
    defer catalogs.deinit();
    try testing.expectEqual(@as(?[]const u8, null), catalogs.global_etag);
    catalogs.model = "mock/m1";
    var loaded = try config.build(arena, .{ .providers = catalogs.merged }, &env);
    catalogs.loaded = &loaded;

    var script: provider_testing.Scripted = .init(testing.io, &.{});
    defer script.deinit();
    const core = try Core.init(testing.allocator, testing.io, .{
        .environ = .empty,
        .providers = &.{.{ .name = "mock", .provider = script.asProvider() }},
        .registry = &.empty,
        .base_prompt = "",
        .models = loaded.models,
        .model = 0,
        .cwd = "/work",
    });
    defer core.deinit();
    try core.start();
    defer core.stop();
    var log: protocol_testing.EventLog(protocol.Message) = .{ .io = testing.io, .skip = protocol_testing.isState };
    defer log.deinit();
    const link = try core.connect(log.deliveries(), null);
    defer link.close();
    const root = try testing.allocator.dupe(u8, core.id);
    _ = link.requests().send(.{ .id = 0, .method = .{ .subscribe = .{ .agent = root } } });
    try log.waitFor(.response, 1);

    catalogs.run(core);
    try log.waitFor(.notice, 1);
    const req = try global_server.received();
    try testing.expect(std.mem.find(u8, req, "if-none-match") == null);
}

test "global catalog loads before cached provider parse and re-parses on refresh" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    try env.put("XDG_CACHE_HOME", try tmp.dir.realPathFileAlloc(testing.io, ".", arena));

    const initial_global =
        \\{"upstream":{"models":{"m1":{"limit":{"context":1000,"output":100},"reasoning":true}}}}
    ;
    const updated_global =
        \\{"upstream":{"models":{
        \\  "m1":{"limit":{"context":1000,"output":100},"reasoning":true},
        \\  "m2":{"limit":{"context":2000,"output":200},"reasoning":true}
        \\}}}
    ;
    try catalog.save(
        arena,
        testing.io,
        try catalog.cachePath(arena, &env, "models-dev"),
        .{ .body = initial_global, .etag = "\"g1\"" },
    );
    try catalog.save(
        arena,
        testing.io,
        try catalog.cachePath(arena, &env, "gw"),
        .{ .body = "{\"drop\":{}}", .etag = "\"p1\"" },
    );

    var provider_server: catalog.TestServer = undefined;
    try provider_server.start(testing.io, "HTTP/1.1 304 Not Modified\r\nconnection: close\r\n\r\n");
    defer provider_server.deinit();
    var global_server: catalog.TestServer = undefined;
    try global_server.start(testing.io, okReply(updated_global, "etag: \"g2\"\r\n"));
    defer global_server.deinit();

    var builder: Registry.Builder = .{ .arena = arena };
    const host = try extension.Host.create(testing.allocator, testing.io, &builder, .{});
    defer host.destroy();
    try host.setSettings(.{});
    const script_code = try arena.print(
        \\jig.providers.gw = {{
        \\  url = "{s}",
        \\  catalog = {{
        \\    url = "models",
        \\    parse = function(doc, cat)
        \\      local out = {{}}
        \\      for id, meta in pairs(cat.upstream or {{}}) do
        \\        if not doc.drop[id] then
        \\          out[id] = {{ id = id, context_window = meta.context_window, max_output = meta.max_output }}
        \\        end
        \\      end
        \\      return out
        \\    end,
        \\  }},
        \\}}
        \\jig.models.catalog = {{ url = "{s}" }}
    , .{ provider_server.url(), global_server.url() });
    try host.loadSource(script_code, "@init.lua");
    const settings = try host.readSettings(arena, .{});

    var notices: std.ArrayList(protocol.Notice) = .empty;
    var catalogs: Catalogs = undefined;
    try catalogs.init(testing.allocator, arena, testing.io, &env, host, &settings, &.{}, &notices);
    defer catalogs.deinit();
    try testing.expectEqual(0, notices.items.len);
    catalogs.model = "gw/m1";
    var loaded = try config.build(arena, .{ .providers = catalogs.merged }, &env);
    catalogs.loaded = &loaded;
    try testing.expectEqual(1, loaded.models.len);
    try testing.expectEqualStrings("m1", loaded.models[0].name);
    try testing.expectEqual(1000, loaded.models[0].context_window);

    var script: provider_testing.Scripted = .init(testing.io, &.{});
    defer script.deinit();
    const core = try Core.init(testing.allocator, testing.io, .{
        .environ = .empty,
        .providers = &.{.{ .name = "gw", .provider = script.asProvider() }},
        .registry = &.empty,
        .base_prompt = "",
        .models = loaded.models,
        .model = 0,
        .cwd = "/work",
    });
    defer core.deinit();
    try core.start();
    defer core.stop();
    var log: protocol_testing.EventLog(protocol.Message) = .{ .io = testing.io, .skip = protocol_testing.isState };
    defer log.deinit();
    const link = try core.connect(log.deliveries(), null);
    defer link.close();
    const root = try testing.allocator.dupe(u8, core.id);
    _ = link.requests().send(.{ .id = 0, .method = .{ .subscribe = .{ .agent = root } } });
    try log.waitFor(.response, 1);

    catalogs.run(core);
    try log.waitFor(.models, 1);
    try core.choose("", "gw/m2", null);
    try log.waitFor(.selection, 2);
    const session = core.sessionWith("") orelse unreachable;
    const chosen = (core.chosen(session) orelse unreachable).entry;
    try testing.expectEqualStrings("m2", chosen.name);
    try testing.expectEqual(2000, chosen.context_window);
    try testing.expectEqual(200, chosen.max_output);
}

test "a publish that changes only models keeps the wait for a provider catalog" {
    var t: CatalogTest = undefined;
    try t.init(testing.io, failing_head, null);
    defer t.deinit();
    try testing.expectEqual(1, t.catalogs.pending.items.len);
    try t.catalogs.publish(t.core, .none);
    try testing.expectEqual(1, t.catalogs.pending.items.len);
    try t.catalogs.publish(t.core, .{ .provider = "other" });
    try testing.expectEqual(1, t.catalogs.pending.items.len);
    try t.catalogs.publish(t.core, .{ .provider = "mock" });
    try testing.expectEqual(0, t.catalogs.pending.items.len);
}

test "no global catalog is fetched without a usable provider" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    try env.put("XDG_CACHE_HOME", try tmp.dir.realPathFileAlloc(testing.io, ".", arena));
    var global_server: catalog.TestServer = undefined;
    try global_server.start(testing.io, okReply(dev_models, ""));
    defer global_server.deinit();
    const auth_sources = [_]auth.Source{.{ .provider = "mock", .env = "MOCK_KEY" }};
    const credentials = try auth.resolve(arena, testing.io, .{
        .sources = &auth_sources,
        .env = &env,
        .now_ms = 0,
    });
    const settings: extension.Host.Settings = .{
        .providers = &.{.{ .name = "mock", .url = "http://127.0.0.1:1/", .catalog = .{ .url = "models" } }},
        .auth = &auth_sources,
        .models = .{ .catalog = .{ .url = global_server.url() } },
    };
    var notices: std.ArrayList(protocol.Notice) = .empty;
    var catalogs: Catalogs = undefined;
    try catalogs.init(testing.allocator, arena, testing.io, &env, null, &settings, credentials, &notices);
    defer catalogs.deinit();
    catalogs.model = "mock/m1";
    var loaded = try config.build(arena, .{ .providers = catalogs.merged, .credentials = credentials }, &env);
    try testing.expectEqual(0, loaded.providers.len);
    catalogs.loaded = &loaded;
    var script: provider_testing.Scripted = .init(testing.io, &.{});
    defer script.deinit();
    const core = try Core.init(testing.allocator, testing.io, .{
        .environ = .empty,
        .providers = &.{.{ .name = "mock", .provider = script.asProvider() }},
        .registry = &.empty,
        .base_prompt = "",
        .models = loaded.models,
        .model = if (loaded.models.len > 0) 0 else null,
        .cwd = "/work",
    });
    defer core.deinit();
    try core.start();
    defer core.stop();
    catalogs.run(core);
    try testing.expectEqual(0, catalogs.global_meta.entries.len);
    try testing.expectEqual(null, catalogs.global_etag);
    const path = try catalog.cachePath(arena, &env, "models-dev");
    try testing.expectError(
        error.FileNotFound,
        std.Io.Dir.cwd().readFileAlloc(testing.io, path, arena, .limited(1024)),
    );
}

test "a model with the name fake that the config has is the one that starts" {
    var loaded: Loaded = undefined;
    try loaded.init(
        &.{},
        .{
            .providers = &.{
                .{ .name = "local", .url = "http://localhost/v1", .models = &.{.{ .name = "fake", .id = "mine" }} },
            },
        },
    );
    defer loaded.deinit();
    try testing.expectEqualStrings("mine", (try loaded.start("fake")).id);
}

test "the tools prompt shows its tool calls as one group and then the answer" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();

    var fake: fake_provider.Fake = .{ .io = testing.io, .cwd = dir.root };
    const core = try Core.init(testing.allocator, testing.io, .{
        .environ = .empty,
        .providers = &.{.{ .name = config.fake_provider, .provider = fake.asProvider() }},
        .registry = &dir.registry,
        .base_prompt = "system",
        .models = (&fake_model)[0..1],
        .model = 0,
        .cwd = dir.root,
    });
    defer core.deinit();
    const ui = try tui.Tui.init(testing.allocator, testing.io);
    defer ui.deinit();
    try core.start();
    defer core.stop();
    const link = try core.connect(ui.deliveries(), null);
    defer link.close();
    try ui.attach(link.requests());
    defer ui.detach();
    try ui.awaitAttach();

    try ui.pane.editor.insert("tools");
    try testing.expect(try ui.handle(.{ .key_press = .{ .codepoint = vaxis.Key.enter } }));
    {
        var watchdog: Watchdog(tui.Queue) = try .start(testing.io, &ui.loop.queue);
        defer watchdog.stop();
        while (true) {
            _ = try ui.handle(try ui.loop.nextEvent());
            const items = ui.pane.feed.transcript.items.items;
            const last = if (items.len > 0) items[items.len - 1] else null;
            const answered = last != null and last.? == .assistant and std.mem.eql(
                u8,
                last.?.assistant.text.items,
                "done",
            );
            if (answered and !ui.pane.feed.transcript.running) {
                break;
            }
        }
    }
    try testing.expectEqualStrings("ho", try dir.read("fake.txt"));

    var screen: Fixture = undefined;
    try screen.init(40, 240);
    defer screen.deinit();
    try ui.draw(screen.win);

    const expected = [_]struct { prefix: []const u8, suffix: []const u8 = "", user: bool = false }{
        .{ .prefix = "\u{2503} tools ", .user = true },
        .{ .prefix = "  running the tools " },
        .{ .prefix = "  4 tool calls" },
        .{ .prefix = "  done " },
    };
    var found: usize = 0;
    var line: u16 = 0;
    while (line < screen.win.height and found < expected.len) : (line += 1) {
        const want = expected[found];
        const row = try screen.row(line, arena);
        if (!std.mem.startsWith(u8, row, want.prefix)) {
            continue;
        }
        try testing.expectStringEndsWith(std.mem.trimEnd(u8, row, " "), want.suffix);
        if (want.user) {
            try testing.expect(!screen.style(2, line).bold);
            try testing.expectEqual(vaxis.Color.default, screen.style(0, line).bg);
        }
        found += 1;
    }
    try testing.expectEqual(expected.len, found);
}

fn shownRows(arena: std.mem.Allocator, io: std.Io, core: *Core, prompt: ?[]const u8) ![]const []const u8 {
    const ui = try tui.Tui.init(testing.allocator, io);
    defer ui.deinit();
    const link = try core.connect(ui.deliveries(), null);
    defer link.close();
    try ui.attach(link.requests());
    defer ui.detach();
    if (prompt) |text| {
        try ui.awaitAttach();
        try ui.pane.editor.insert(text);
        try testing.expect(try ui.handle(.{ .key_press = .{ .codepoint = vaxis.Key.enter } }));
    }
    {
        var watchdog: Watchdog(tui.Queue) = try .start(io, &ui.loop.queue);
        defer watchdog.stop();
        var running = false;
        var ended = false;
        while (!ended) {
            const event = try ui.loop.nextEvent();
            if (prompt == null) {
                ended = event == .core and event.core.message == .replay_ended;
            } else if (event == .core) {
                if (protocol_testing.turnStateOf(event.core.message)) |now| switch (now.state) {
                    .running => running = true,
                    .idle => ended = running,
                };
            }
            _ = try ui.handle(event);
        }
    }
    ui.pane.feed.transcript.setTools(.expanded);
    var screen: Fixture = undefined;
    try screen.init(40, 120);
    defer screen.deinit();
    try ui.draw(screen.win);
    const rows = try arena.alloc([]const u8, screen.win.height - 3 - ui.screen.footer_rows.len);
    for (rows, 0..) |*row, line| row.* = try screen.row(@intCast(line), arena);
    return rows;
}

test "a TUI that attaches to a core with an earlier session shows the same rows as the TUI that ran it" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();
    var state = testing.tmpDir(.{});
    defer state.cleanup();
    const id = "20260102T030405-0123abcd";

    var fake: fake_provider.Fake = .{ .io = testing.io, .cwd = dir.root };
    var options: Core.Options = .{
        .environ = .empty,
        .providers = &.{.{ .name = config.fake_provider, .provider = fake.asProvider() }},
        .registry = &.empty,
        .base_prompt = "system",
        .models = (&fake_model)[0..1],
        .model = 0,
        .cwd = dir.root,
    };

    const journal = try testing.allocator.create(Journal);
    try journal.create(testing.io, state.dir, id, dir.root);
    options.journal = journal;
    const before = before: {
        const core = try Core.init(testing.allocator, testing.io, options);
        defer core.deinit();
        try core.start();
        break :before try shownRows(arena, testing.io, core, "tools");
    };

    const reopened = try testing.allocator.create(Journal);
    const loaded = try reopened.open(testing.allocator, testing.io, state.dir, id, null);
    options.journal = reopened;
    testing.allocator.free(loaded.id);
    testing.allocator.free(loaded.selection.?.model);
    options.history = loaded.history;
    options.has_nested = loaded.has_nested;
    options.posts = loaded.posts;
    const core = try Core.init(testing.allocator, testing.io, options);
    defer core.deinit();
    try core.start();
    const after = try shownRows(arena, testing.io, core, null);

    var filled: usize = 0;
    for (before, after) |want, got| {
        try testing.expectEqualStrings(want, got);
        filled += @intFromBool(std.mem.trim(u8, want, " ").len > 0);
    }
    try testing.expect(filled >= 7);
}

test "sandbox seals launcher and checks command rules even without shims" {
    if (!sandbox.supported) return error.SkipZigTest;
    const io = testing.io;
    var temp: tools.TestDir = try .init(io);
    defer temp.deinit();
    const arena = temp.arena();
    const program = try temp.write("program", "launcher");
    var environ: std.process.Environ.Map = .init(arena);
    try environ.put("TMPDIR", temp.root);
    try environ.put("PATH", "");
    const runtime_dir: runtime.Runtime = try .create(testing.allocator, arena, io, &environ, "test-session", .{
        .program = program,
        .name = sandbox.launcher_name,
    });
    defer runtime.removeRoot(io, runtime_dir.root);

    const cases = [_]struct { []const sandbox.Command, bool }{
        .{ &.{}, false },
        .{ &.{.{ .name = "jig_test_missing_command", .decision = .{ .rules = .{} } }}, true },
    };
    for (cases) |case| {
        var problems: std.ArrayList(Core.Problem) = .empty;
        var shim_set: ?*shims.Shims = null;
        defer if (shim_set) |set| set.destroy();
        const spec: sandbox.Spec = .{ .write = .{ .allow = &.{"/"} }, .commands = case[0] };
        const limits = (try sandboxFor(
            testing.allocator,
            arena,
            io,
            .{ .cwd = temp.root, .runtime = runtime_dir, .environ = &environ, .specs = &.{spec} },
            &problems,
            &shim_set,
        )).?;
        defer if (limits.watch) |watch| watch.stop();
        try testing.expectEqualStrings(runtime_dir.launcher.?, limits.launcher.?);
        try testing.expect(!limits.policy.allows(.write, runtime_dir.launcher.?));
        const unbound = for (problems.items) |problem| {
            if (std.mem.find(u8, problem.text, "cannot make their shims") != null) break true;
        } else false;
        try testing.expectEqual(case[1], shim_set != null or unbound);
        try testing.expectEqual(shim_set != null, limits.hints != null);
    }
}

test "sandbox allows reading sessions_root at base rank so user rules can override it" {
    const io = testing.io;
    var temp: tools.TestDir = try .init(io);
    defer temp.deinit();
    const arena = temp.arena();
    try temp.tmp.dir.createDirPath(io, "sessions/proj/active/output");
    try temp.tmp.dir.createDirPath(io, "sessions/other");
    const root = try std.Io.Dir.path.join(arena, &.{ temp.root, "sessions" });
    const other_file = try std.Io.Dir.path.join(arena, &.{ root, "other", "s.jsonl" });
    const spill_file = try std.Io.Dir.path.join(arena, &.{ root, "proj", "active", "output", "out.txt" });
    const spill_dir = try std.Io.Dir.path.join(arena, &.{ root, "proj", "active", "output" });

    var problems: std.ArrayList([]const u8) = .empty;
    const default_sessions: sandbox.Spec = .{ .read = .{ .allow = &.{root} } };
    const default_policy = try sandbox.build(arena, io, &.{ default_sessions, .{} }, .{
        .cwd = temp.root,
        .readable = &.{spill_dir},
    }, &problems);
    try testing.expect(default_policy.allows(.read, other_file));
    try testing.expect(default_policy.allows(.read, spill_file));
    try testing.expect(!default_policy.allows(.write, other_file));

    const user_deny: sandbox.Spec = .{
        .read = .{ .deny = &.{root} },
        .write = .{ .allow = &.{root} },
    };
    const custom_policy = try sandbox.build(arena, io, &.{ default_sessions, user_deny }, .{
        .cwd = temp.root,
        .readable = &.{spill_dir},
    }, &problems);
    try testing.expect(!custom_policy.allows(.read, other_file));
    try testing.expect(custom_policy.allows(.read, spill_file));
    try testing.expect(custom_policy.allows(.write, other_file));
    try testing.expect(!custom_policy.allows(.write, spill_file));
}

test "resolveShims collects resolved executable paths for shimmed commands and skips writable ones" {
    const io = testing.io;
    var temp: tools.TestDir = try .init(io);
    defer temp.deinit();
    const arena = temp.arena();
    for ([_][]const u8{ "ro1", "ro2", "rw" }) |dir| try temp.tmp.dir.createDirPath(io, dir);
    for ([_][]const u8{ "ro1/target", "ro2/allowed_cmd", "ro1/denied_cmd", "rw/writable_cmd" }) |sub| {
        try temp.tmp.dir.writeFile(io, .{ .sub_path = sub, .data = "", .flags = .{ .permissions = .executable_file } });
    }
    try temp.tmp.dir.symLink(io, "target", "ro1/allowed_cmd", .{});
    try temp.tmp.dir.symLink(io, "rw", "rw_link", .{ .is_directory = true });
    try temp.tmp.dir.symLink(io, "../ro1/target", "rw/link_to_ro", .{});

    const ro1 = try std.Io.Dir.path.join(arena, &.{ temp.root, "ro1" });
    const ro2 = try std.Io.Dir.path.join(arena, &.{ temp.root, "ro2" });
    const rw = try std.Io.Dir.path.join(arena, &.{ temp.root, "rw" });
    const rw_link = try std.Io.Dir.path.join(arena, &.{ temp.root, "rw_link" });
    const path_env = try arena.print("{s}:{s}:{s}", .{ ro1, ro2, rw_link });

    var rules: std.ArrayList([]const u8) = .empty;
    const spec: sandbox.Spec = .{ .write = .{ .allow = &.{rw} } };
    const policy = try sandbox.build(arena, io, &.{spec}, .{ .cwd = temp.root }, &rules);
    const commands: []const sandbox.Command = &.{
        .{ .name = "allowed_cmd", .decision = .{ .rules = .{} } },
        .{ .name = "denied_cmd", .decision = .{ .deny = "nope" } },
        .{ .name = "writable_cmd", .decision = .{ .rules = .{} } },
        .{ .name = "link_to_ro", .decision = .{ .rules = .{} } },
    };
    var problems: std.ArrayList(Core.Problem) = .empty;
    const resolved = try resolveShims(arena, io, temp.root, path_env, &policy, commands, &problems);

    try testing.expectEqual(@as(usize, 2), resolved.names.len);
    try testing.expectEqualStrings("allowed_cmd", resolved.names[0]);
    try testing.expectEqualStrings("denied_cmd", resolved.names[1]);
    try testing.expectEqual(@as(usize, 3), resolved.blocked_exec.len);
    try testing.expectEqualStrings(try std.Io.Dir.path.join(arena, &.{ ro1, "target" }), resolved.blocked_exec[0]);
    try testing.expectEqualStrings(try std.Io.Dir.path.join(arena, &.{ ro2, "allowed_cmd" }), resolved.blocked_exec[1]);
    try testing.expectEqualStrings(try std.Io.Dir.path.join(arena, &.{ ro1, "denied_cmd" }), resolved.blocked_exec[2]);
    try testing.expectEqual(@as(usize, 2), problems.items.len);
}

test "loadSettings skips MCP namespaces that conflict with registered tools" {
    var temp: tools.TestDir = try .init(testing.io);
    defer temp.deinit();
    const arena = temp.arena();
    _ = try temp.write("cfg/jig/init.lua",
        \\local server = { command = { "example" } }
        \\jig.mcp.read = server
        \\jig.mcp["local docs"] = server
        \\jig.mcp.job = server
        \\jig.mcp.good = server
        \\jig.mcp["bad__name"] = server
        \\jig.mcp["good_"] = server
        \\jig.tool { name = "local_docs", advance = function() end }
    );
    var env: std.process.Environ.Map = .init(arena);
    try env.put("XDG_CONFIG_HOME", try std.Io.Dir.path.join(arena, &.{ temp.root, "cfg" }));
    try env.put("HOME", temp.root);
    var err: std.Io.Writer.Allocating = .init(testing.allocator);
    defer err.deinit();
    const settings = try loadSettings(testing.allocator, arena, testing.io, &env, temp.root, &err.writer);
    try testing.expectEqual(1, settings.mcp.len);
    try testing.expectEqualStrings("good", settings.mcp[0].name);
    for ([_][]const u8{ "read", "local docs", "job", "bad__name", "good_", "rename" }) |name| {
        try testing.expect(std.mem.find(u8, err.written(), name) != null);
    }
}

test "loadSettings runs init.lua with jig.paths available" {
    const io = testing.io;
    var temp: tools.TestDir = try .init(io);
    defer temp.deinit();
    const arena = temp.arena();
    _ = try temp.write("cfg/jig/init.lua",
        \\assert(type(jig.paths.config) == "string")
        \\jig.mcp["work"] = { url = "https://mcp.example.com/mcp" }
        \\jig.providers["acme"] = { url = "https://llm.example/${TENANT}/v1/" }
    );
    var env: std.process.Environ.Map = .init(arena);
    try env.put("XDG_CONFIG_HOME", try std.Io.Dir.path.join(arena, &.{ temp.root, "cfg" }));
    try env.put("HOME", temp.root);
    var err: std.Io.Writer.Allocating = .init(testing.allocator);
    defer err.deinit();
    const settings = try loadSettings(testing.allocator, arena, io, &env, temp.root, &err.writer);
    try testing.expectEqualStrings("", err.written());
    try testing.expectEqual(@as(usize, 1), settings.mcp.len);
    try testing.expectEqualStrings("work", settings.mcp[0].name);
    try testing.expectEqualStrings("https://mcp.example.com/mcp", settings.mcp[0].transport.http.url);
    const acme = for (settings.providers) |provider| {
        if (std.mem.eql(u8, provider.name, "acme")) break provider;
    } else return error.NoProvider;
    try testing.expectEqualStrings("https://llm.example/${TENANT}/v1/", acme.url);
}

test "without init.lua the settings hold the built-in providers" {
    var temp: tools.TestDir = try .init(testing.io);
    defer temp.deinit();
    const arena = temp.arena();
    var env: std.process.Environ.Map = .init(arena);
    try env.put("XDG_CONFIG_HOME", try std.Io.Dir.path.join(arena, &.{ temp.root, "cfg" }));
    try env.put("HOME", temp.root);
    var err: std.Io.Writer.Allocating = .init(testing.allocator);
    defer err.deinit();
    const settings = try loadSettings(testing.allocator, arena, testing.io, &env, temp.root, &err.writer);
    try testing.expectEqual(config.builtin_providers.len, settings.providers.len);
    try testing.expectEqual(@as(usize, 0), settings.mcp.len);
}

test "loadSettings writes init.lua errors" {
    var temp: tools.TestDir = try .init(testing.io);
    defer temp.deinit();
    const arena = temp.arena();
    _ = try temp.write("cfg/jig/init.lua",
        \\local answer = 42
        \\error("stop here")
    );
    var env: std.process.Environ.Map = .init(arena);
    try env.put("XDG_CONFIG_HOME", try std.Io.Dir.path.join(arena, &.{ temp.root, "cfg" }));
    try env.put("HOME", temp.root);
    var err: std.Io.Writer.Allocating = .init(testing.allocator);
    defer err.deinit();
    _ = try loadSettings(testing.allocator, arena, testing.io, &env, temp.root, &err.writer);
    try testing.expectEqualStrings("init.lua:2: stop here\n", err.written());
}

test "each place limits write and bash to its own directory when the rules allow writes in \".\"" {
    const io = testing.io;
    var temp: tools.TestDir = try .init(io);
    defer temp.deinit();
    const arena = temp.arena();
    try temp.tmp.dir.createDirPath(io, "a");
    try temp.tmp.dir.createDirPath(io, "b");
    const dir_a = try temp.path("a");
    const dir_b = try temp.path("b");

    var environ: std.process.Environ.Map = .init(arena);
    try environ.put("TMPDIR", temp.root);
    try environ.put("PATH", "/bin:/usr/bin");
    const runtime_dir: ?runtime.Runtime = if (sandbox.supported)
        try runtime.Runtime.create(testing.allocator, arena, io, &environ, "test-session", .{
            .program = try helpers.builtJig(arena, testing.io),
            .name = sandbox.launcher_name,
        })
    else
        null;
    defer if (runtime_dir) |staged| runtime.removeRoot(io, staged.root);
    var problems: std.ArrayList(Core.Problem) = .empty;
    var shim_set: ?*shims.Shims = null;
    var limits = (try sandboxFor(testing.allocator, arena, io, .{
        .cwd = dir_a,
        .runtime = runtime_dir,
        .environ = &environ,
        .specs = &.{.{ .write = .{ .allow = &.{"."} } }},
    }, &problems, &shim_set)).?;
    defer if (limits.watch) |watch| watch.stop();

    var context_cache: FileCache = .{ .gpa = testing.allocator };
    defer context_cache.deinit();
    var skill_cache: FileCache = .{ .gpa = testing.allocator };
    defer skill_cache.deinit();
    var prompt_source: system_prompt.Source = .{
        .io = io,
        .cwd = dir_a,
        .context_cache = &context_cache,
        .skill_cache = &skill_cache,
    };
    var session_env: SessionEnv = .{
        .gpa = testing.allocator,
        .io = io,
        .environ = &environ,
        .limits = &limits,
        .prompt_source = &prompt_source,
        .skill_specs = &.{},
        .agent_dirs = &.{},
        .agent_settings = &.{},
    };
    defer session_env.deinit();
    const places = session_env.builder();
    const b = try places.build(places.ctx, dir_b);
    defer places.free(places.ctx, b);
    try testing.expect(std.mem.find(u8, b.prompt.?.sandbox, dir_b) != null);

    const cases = [_]struct { place: *const sandbox.Sandbox, own: []const u8, other: []const u8 }{
        .{ .place = &limits, .own = "a", .other = "b" },
        .{ .place = b.sandbox.?, .own = "b", .other = "a" },
    };
    for (cases) |case| {
        temp.sandbox = case.place;
        const own = try arena.print("{s}/{s}/from_{s}.txt", .{ temp.root, case.own, case.own });
        const other = try arena.print("{s}/{s}/from_{s}.txt", .{ temp.root, case.other, case.own });
        try testing.expect(!temp.call("write", .{ .path = own, .content = "own" }).is_error);
        try testing.expect(temp.call("write", .{ .path = other, .content = "other" }).is_error);
        if (!sandbox.supported) continue;
        const script = try arena.print("echo own > {s}.sh; echo other > {s}.sh", .{ own, other });
        _ = temp.call("bash", .{ .command = script, .timeout = 20, .cwd = temp.root });
        const written = try arena.print("{s}/from_{s}.txt.sh", .{ case.own, case.own });
        try testing.expectEqualStrings("own\n", try temp.read(written));
        const denied = try arena.print("{s}/from_{s}.txt.sh", .{ case.other, case.own });
        try testing.expectError(error.FileNotFound, temp.tmp.dir.statFile(io, denied, .{}));
    }
}

test "a place has the problems, skills, agents and default model of its directory" {
    const io = testing.io;
    var temp: tools.TestDir = try .init(io);
    defer temp.deinit();
    const dir_a = try std.Io.Dir.path.join(temp.arena(), &.{ temp.root, "proj_a" });
    const dir_b = try std.Io.Dir.path.join(temp.arena(), &.{ temp.root, "proj_b" });
    try temp.tmp.dir.createDirPath(io, "proj_a");
    try temp.tmp.dir.createDirPath(io, "proj_b/.jig/agents");
    try temp.tmp.dir.createDirPath(io, "proj_b/.jig/skills/zig");
    try temp.tmp.dir.createDirPath(io, "proj_b/.agents/skills/zig");
    _ = try temp.write("proj_b/.jig/agents/default.md",
        \\---
        \\model: fake/narrow
        \\thinking: low
        \\---
    );
    _ = try temp.write("proj_b/.jig/agents/bare.md", "Help out.");
    _ = try temp.write("proj_b/.jig/agents/helper.md",
        \\---
        \\name: helper
        \\description: Helper child agent
        \\---
        \\Help out.
    );
    const skill = "---\nname: zig\ndescription: Zig.\n---\n";
    _ = try temp.write("proj_b/.jig/skills/zig/SKILL.md", skill);
    _ = try temp.write("proj_b/.agents/skills/zig/SKILL.md", skill);

    var env_map: std.process.Environ.Map = .init(temp.arena());
    var context_cache: FileCache = .{ .gpa = testing.allocator };
    defer context_cache.deinit();
    var skill_cache: FileCache = .{ .gpa = testing.allocator };
    defer skill_cache.deinit();
    var prompt_source: system_prompt.Source = .{
        .io = io,
        .cwd = dir_a,
        .context_cache = &context_cache,
        .skill_cache = &skill_cache,
    };
    var session_env: SessionEnv = .{
        .gpa = testing.allocator,
        .io = io,
        .environ = &env_map,
        .limits = null,
        .prompt_source = &prompt_source,
        .skill_specs = &.{ ".jig/skills", ".agents/skills" },
        .agent_dirs = &.{".jig/agents"},
        .agent_settings = &.{},
    };
    defer session_env.deinit();
    const places = session_env.builder();

    const b = try places.build(places.ctx, dir_b);
    defer places.free(places.ctx, b);
    try testing.expectEqualStrings(dir_b, b.cwd);
    try testing.expectEqualStrings(dir_b, b.prompt.?.cwd);
    try testing.expect(b.read.eql(.initMany(&.{ .agents, .skills })));
    try testing.expectEqual(2, b.problems.len);
    try testing.expectEqual(.agents, b.problems[0].source);
    try testing.expect(std.mem.find(u8, b.problems[0].text, "bare") != null);
    try testing.expectEqual(.skills, b.problems[1].source);
    try testing.expectStringStartsWith(b.problems[1].text, "the skill zig is in more than one place");
    try testing.expectEqualStrings("fake/narrow", b.agents.?.root_agent.?.model.?);
    try testing.expectEqual(.low, b.agents.?.root_agent.?.thinking.?);
    try testing.expectEqualStrings("Helper child agent", b.agents.?.find("helper").?.description);

    const a = try places.build(places.ctx, dir_a);
    defer places.free(places.ctx, a);
    try testing.expectEqual(0, a.problems.len);
    try testing.expectEqual(null, a.agents.?.find("helper"));
    try testing.expectEqual(null, a.agents.?.root_agent.?.model);
}

const testing = std.testing;

test "MCP completion yields to another action and stops on shutdown" {
    const io = testing.io;
    var events: mcp.TestEvents = undefined;
    try events.init(io, .{});
    defer events.deinit();
    var ext: extension.TestHost = undefined;
    try ext.init(io, .{});
    defer ext.deinit();
    try ext.loadClean(
        \\jig.attachment {
        \\  name="slow", prefix="#",
        \\  complete=function() return {assert(jig.tools.work.search({q="wait"}))[1].text} end,
        \\}
        \\jig.action {name="demo.ping", label="Ping", execute=function() return "pong" end}
    );
    ext.made = ext.builder.registry();
    ext.made.dynamic = events.servers.dynamic();
    ext.host.tool_registry = &ext.made;
    defer ext.host.tool_registry = null;
    try core_module.checkStalledCompletion(io, &ext.made, ext.host, &events.fake.waiting);
}

test "MCP attachment resolution, disconnect, and recovery settle each request once" {
    const io = testing.io;
    var events: mcp.TestEvents = undefined;
    try events.init(io, .{});
    defer events.deinit();
    var ext: extension.TestHost = undefined;
    try ext.init(io, .{});
    defer ext.deinit();
    try ext.loadClean(
        \\local function search(q)
        \\  local found, err = jig.tools.work.search({q=q})
        \\  if not found then return nil, err end
        \\  return found[1].text
        \\end
        \\jig.attachment {
        \\  name="task", prefix="#",
        \\  complete=function(_, q)
        \\    local text, err = search(q)
        \\    if not text then error(err) end
        \\    return {text}
        \\  end,
        \\  resolve=function(_, v)
        \\    local text, err = search(v)
        \\    if not text then return nil, err end
        \\    return { content = text }
        \\  end,
        \\}
        \\jig.action {name="demo.find", label="Find", execute=function()
        \\  local text, err = search("action")
        \\  if not text then error(err) end
        \\  return text
        \\end}
    );
    ext.made = ext.builder.registry();
    ext.made.dynamic = events.servers.dynamic();
    ext.host.tool_registry = &ext.made;
    defer ext.host.tool_registry = null;
    try core_module.checkMcpAttachmentLifecycle(io, &ext.made, ext.host, &events.fake);
}

test "in-flight MCP refresh settles active completion once and invalidates saved references" {
    const io = testing.io;
    var events: mcp.TestEvents = undefined;
    try events.init(io, .{});
    defer events.deinit();
    var ext: extension.TestHost = undefined;
    try ext.init(io, .{});
    defer ext.deinit();
    try ext.loadClean(
        \\local saved
        \\jig.attachment {
        \\  name="task", prefix="#",
        \\  complete=function(_, q)
        \\    local tool = jig.tools.work.search
        \\    saved = saved or tool
        \\    local found, err = tool({q=q})
        \\    assert(found, err)
        \\    return {found[1].text}
        \\  end,
        \\}
        \\jig.action {name="demo.stale", label="Stale", execute=function()
        \\  local failed, err = saved({q="old"})
        \\  assert(not failed and err:find("no longer available"), err)
        \\  local fresh = assert(jig.tools.work.search({q="fresh"}))
        \\  assert(fresh[1].text == "search found fresh")
        \\  return "stale-ok"
        \\end}
    );
    ext.made = ext.builder.registry();
    ext.made.dynamic = events.servers.dynamic();
    ext.host.tool_registry = &ext.made;
    defer ext.host.tool_registry = null;
    try core_module.checkInFlightMcpRefresh(io, &ext.made, ext.host, &events.fake, events.servers);
}

test "shutdown cancels in-flight MCP resolution and settles cleanly" {
    const io = testing.io;
    var events: mcp.TestEvents = undefined;
    try events.init(io, .{});
    defer events.deinit();
    var ext: extension.TestHost = undefined;
    try ext.init(io, .{});
    defer ext.deinit();
    try ext.loadClean(
        \\jig.attachment {
        \\  name="task", prefix="#",
        \\  resolve=function(_, v)
        \\    local found, err = jig.tools.work.search({q=v})
        \\    if not found then return nil, err end
        \\    return { content = found[1].text }
        \\  end,
        \\}
    );
    ext.made = ext.builder.registry();
    ext.made.dynamic = events.servers.dynamic();
    ext.host.tool_registry = &ext.made;
    defer ext.host.tool_registry = null;
    try core_module.checkStalledMcpResolutionShutdown(io, &ext.made, ext.host, &events.fake);
}

test "a wrapped MCP event remains in the outer job across coordinated restart" {
    const DeliveryGate = struct {
        const Self = @This();
        const timeout: std.Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(10), .clock = .awake } };
        entered: std.Io.Event = .unset,
        release: std.Io.Event = .unset,

        fn execute(tool: *const tools.Tool, ctx: tools.Context, arena: std.mem.Allocator, _: []const u8) tools.Result {
            const self: *Self = @ptrCast(@alignCast(tool.ctx.?));
            self.entered.set(ctx.env.io);
            self.release.waitTimeout(ctx.env.io, timeout) catch return tools.fail(arena, "gate timeout", .{});
            return tools.plainResult(arena, "ok", false);
        }
    };
    const io = testing.io;
    for (std.meta.tags(core_module.WrappedScenario)) |scenario| {
        var events: mcp.TestEvents = undefined;
        try events.init(io, .{ .quiet = scenario != .event, .finish_on_resume = scenario == .cursor });
        defer events.deinit();
        var gate: DeliveryGate = .{};
        var host: extension.TestHost = undefined;
        try host.init(io, .{});
        defer host.deinit();
        try host.builder.register(try events.watch());
        try host.builder.register(.{
            .name = "barrier",
            .parameters_json = "{}",
            .description = "Waits for release.",
            .ctx = &gate,
            .execute = DeliveryGate.execute,
        });
        try host.loadClean(
            \\local starts, finishes = 0, 0
            \\jig.tool { name = "totals", advance = function() return starts .. "/" .. finishes end }
            \\jig.tool { name = "wrapped", advance = function(ctx, args, state)
            \\  assert(args.q == "cats")
            \\  if state == nil then
            \\    starts = starts + 1
            \\    return {id = 17}, nil, {phase = "waiting"}
            \\  end
            \\  local r, e, next = ctx.tools.watch.advance({q = args.q}, state.inner)
            \\  if e then return nil, e end
            \\  if next then
            \\    if next.result then ctx.tools.barrier.execute({}) end
            \\    return nil, nil, {phase = "ready", inner = next}
            \\  end
            \\  assert(state.phase == "ready" and r.data.q == args.q)
            \\  finishes = finishes + 1
            \\  return "delivered " .. r.eventId
            \\end }
        );
        const registry = host.builder.registry();
        try core_module.checkWrappedRestart(
            host.dir.arena(),
            io,
            &registry,
            &gate.entered,
            &gate.release,
            scenario,
        );
        const resumed = scenario == .cursor or scenario == .immediate;
        try testing.expectEqual(@as(u32, if (resumed) 2 else 1), events.fake.streams.load(.acquire));
        try testing.expectEqual(@as(u32, @intFromBool(resumed)), events.fake.resumed_streams.load(.acquire));
        const completed = scenario == .cursor or scenario == .event;
        try testing.expectEqualStrings(if (completed) "1/1" else "1/0", host.call("totals", "{}").text);
    }
}
