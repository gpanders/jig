//! The `jig` table of Lua: what `init.lua` uses to add tools, hooks and
//! settings to a core.

const std = @import("std");
const auth = @import("auth.zig");
const compaction = @import("compaction.zig");
const config = @import("config.zig");
const lua = @import("lua.zig");
const LuaActor = @import("LuaActor.zig");
const trace = @import("trace.zig");
const mcp = @import("mcp.zig");
const models = @import("models.zig");
const protocol = @import("protocol.zig");
const provider = @import("provider.zig");
const registry = @import("registry.zig");
const system_prompt = @import("prompt.zig");
const sandbox = @import("sandbox.zig");
const shims = @import("shims.zig");
const tools = @import("tools.zig");
const widgets = @import("ui/widgets.zig");
const overlays = @import("ui/overlay.zig");
const actions = @import("ui/actions.zig");
const keys = @import("ui/keys.zig");
const Abort = @import("abort.zig").Abort;
const Ended = @import("ui/Ended.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const assert = std.debug.assert;
const c = lua.c;
const State = lua.State;
const library = @import("library.zig");

/// The definitions of the `jig` table for the Lua language server.
pub const types = @embedFile("jig.lua");

/// The functions of the `jig` table.
pub const functions = .{
    .{ "tool", tool },
    .{ "on", on },
    .{ "notify", notify },
    .{ "usage", usage },
    .{ "bind", bind },
    .{ "unbind", unbind },
    .{ "bindings", bindingList },
};

/// The functions of the `jig.ui` table.
pub const ui_functions = .{
    .{ "footer", uiFooter },
    .{ "editor", uiEditor },
    .{ "spinner", uiSpinner },
    .{ "open", uiOpen },
    .{ "list", widgetOf("list") },
    .{ "field", widgetOf("field") },
    .{ "column", widgetOf("column") },
    .{ "row", widgetOf("row") },
    .{ "box", widgetOf("box") },
    .{ "select", uiSelect },
    .{ "confirm", uiConfirm },
    .{ "ask", uiAsk },
};

/// The name of the metatable of the handle of an overlay.
const overlay_meta = "jig.overlay";

/// The names of the metatables of a span and of a segment that `..` made.
const span_meta = "jig.span";
const segment_meta = "jig.segment";

/// The functions of the `jig.json` table.
pub const json_functions = .{
    .{ "encode", jsonEncode },
    .{ "decode", jsonDecode },
    .{ "array", jsonArray },
};

pub const Notice = struct { level: tools.Notify.Level, text: []const u8 };

pub const Options = struct {
    /// The most bytes that Lua code may hold.
    memory_limit: usize = 256 * 1024 * 1024,
};

/// A Lua VM with the `jig` table and a registry builder for init.
pub const Host = struct {
    gpa: Allocator,
    io: Io,
    vm: *lua.Vm,
    builder: ?*registry.Registry.Builder,
    /// Arena backing registered tools, hooks and callbacks for the host lifetime.
    kept: std.heap.ArenaAllocator,
    parse_refs: std.ArrayList(c_int) = .empty,
    /// Fallback arena for Lua callbacks running outside a job (e.g. finalizers during VM teardown).
    scratch: std.heap.ArenaAllocator,
    lua_actor: LuaActor,
    stage: Stage = .serving,
    /// Active fire-and-forget jobs posted to `lua_actor`.
    posted: std.DoublyLinkedList = .{},
    posted_lock: Io.Mutex = .init,
    /// Notices buffered before `sink` is attached.
    notices: std.ArrayList(Notice) = .empty,
    sink: ?tools.Notify = null,
    selector: ?Selector = null,
    reporter: ?Reporter = null,
    /// Key bindings modified by `jig.bind`. Must outlive the host.
    bindings: ?*actions.Bindings = null,
    actor: ?Actor = null,
    overlayer: ?Overlayer = null,
    /// Lua registry table of open overlays keyed by overlay ID.
    open_overlays: c_int = c.LUA_NOREF,
    /// Pending hook waits keyed by overlay ID.
    waits: std.AutoHashMapUnmanaged(u32, Wait) = .empty,
    waits_lock: Io.Mutex = .init,
    cwd: []const u8 = "",
    environ: ?*const std.process.Environ.Map = null,
    read_limit: usize = library.max_read,
    session: []const u8 = "",
    start_model: []const u8 = "",
    start_thinking: models.Level = models.default_level,
    abort: ?*const Abort = null,
    tool_registry: ?*const registry.Registry = null,
    /// Hash of the last failure for each widget. Zero after a successful render.
    failures: std.EnumArray(WidgetRun.Kind, u64) = .initFill(0),

    const Running = struct {
        ctx: tools.Context,
        arena: Allocator,
        /// Result returned by the last `ctx.tools` call.
        last: ?tools.Result = null,
    };

    const Rendering = struct {
        ctx: tools.RenderContext,
    };

    const Stage = enum { serving, ending };

    /// Per-request Lua execution context owned by the caller for the duration of a job.
    pub const Job = struct {
        request: LuaActor.Request,
        host: *Host,
        scratch: std.heap.ArenaAllocator,
        running: ?*Running = null,
        rendering: ?Rendering = null,
        delivering: ?u32 = null,
        arg: *anyopaque = undefined,

        pub fn init(self: *Job, host: *Host, kind: LuaActor.Kind, abort: ?*const Abort) void {
            self.* = .{
                .request = .{
                    .kind = kind,
                    .ctx = self,
                    .start = undefined,
                    .finish = finishNothing,
                    .abort = abort,
                    .arena = undefined,
                },
                .host = host,
                .scratch = .init(host.scratch.child_allocator),
            };
            self.request.arena = self.scratch.allocator();
        }

        pub fn deinit(self: *Job) void {
            self.scratch.deinit();
            self.* = undefined;
        }

        pub fn message(self: *const Job) []const u8 {
            return self.request.message() orelse "";
        }

        fn finishNothing(_: *anyopaque, _: State, _: c_int) void {}
    };

    fn job(self: *const Host) ?*Job {
        if (self.stage == .ending) return null;
        const request = self.lua_actor.running orelse return null;
        return @fieldParentPtr("request", request);
    }

    /// Returns the active job's scratch arena, or `self.scratch` during VM teardown.
    pub fn jobArena(self: *Host) Allocator {
        const work = self.job() orelse return self.scratch.allocator();
        return work.scratch.allocator();
    }

    /// Runs non-yielding `body` synchronously on `lua_actor`.
    pub fn runBody(
        self: *Host,
        work: *Job,
        comptime T: type,
        comptime body: fn (vm: *lua.Vm, arg: *T) void,
        arg: *T,
    ) error{Lua}!void {
        const Adapter = struct {
            fn start(ctx: *anyopaque, _: State) ?u16 {
                const running: *Job = @ptrCast(@alignCast(ctx));
                body(running.host.vm, @ptrCast(@alignCast(running.arg)));
                return null;
            }
        };
        work.arg = arg;
        work.request.start = Adapter.start;
        self.lua_actor.call(&work.request);
        if (work.request.failure != null) return error.Lua;
    }

    /// Runs a yieldable `T.start`/`T.finish` request synchronously on `lua_actor`.
    fn runWith(self: *Host, work: *Job, comptime T: type, ctx: *anyopaque) error{Lua}!void {
        work.request.ctx = ctx;
        work.request.start = T.start;
        work.request.finish = T.finish;
        self.lua_actor.call(&work.request);
        if (work.request.failure != null) return error.Lua;
    }

    fn runSetUp(
        self: *Host,
        comptime T: type,
        comptime body: fn (vm: *lua.Vm, arg: *T) void,
        arg: *T,
    ) error{OutOfMemory}!void {
        var work: Job = undefined;
        work.init(self, .task, null);
        defer work.deinit();
        self.runBody(&work, T, body, arg) catch return error.OutOfMemory;
    }

    fn renderContext(self: *const Host) tools.RenderContext {
        if (self.job()) |work| if (work.rendering) |rendering| return rendering.ctx;
        return .{ .cwd = self.cwd };
    }

    fn registered(self: *const Host, name: []const u8) ?*const tools.Tool {
        if (self.tool_registry) |made| return made.find(name);
        const builder = self.builder orelse return null;
        const made = builder.registry();
        return made.find(name);
    }

    fn usable(self: *const Host, name: []const u8) ?*const tools.Tool {
        const work = self.job() orelse return null;
        if (work.running) |running| return (running.ctx.tools orelse return null).find(name);
        const rendering = work.rendering orelse return null;
        if (rendering.ctx.tools) |limited| return limited.find(name);
        return self.registered(name);
    }

    /// Reads or updates the active model and thinking level. Safe from any task.
    pub const Selector = struct {
        ctx: *anyopaque,
        get: *const fn (ctx: *anyopaque) Current,
        set: *const fn (ctx: *anyopaque, model: ?[]const u8, level: ?models.Level) Error!void,

        pub const Current = struct {
            /// `provider/name`, empty when no model is usable. Lives as long as the core.
            model: []const u8,
            level: models.Level,
            reasons: bool = true,
        };

        pub const Error = error{ UnknownModel, AmbiguousModel, ProviderUnavailable, NoModel };
    };

    /// Lists and triggers currently available core actions. Safe from any task.
    pub const Actor = struct {
        ctx: *anyopaque,
        list: *const fn (ctx: *anyopaque, arena: Allocator) Allocator.Error![]const widgets.Hint,
        trigger: *const fn (ctx: *anyopaque, name: []const u8) bool,
    };

    pub const Overlayer = struct {
        ctx: *anyopaque,
        open: *const fn (ctx: *anyopaque, overlay: overlays.Overlay, handler: overlays.Handler) Allocator.Error!u32,
        update: *const fn (ctx: *anyopaque, id: u32, overlay: overlays.Overlay) Allocator.Error!void,
        close: *const fn (ctx: *anyopaque, id: u32) void,
    };

    const Wait = struct {
        hook: []const u8,
        /// Owned by the waiting hook; signaled once the dialog finishes.
        answered: *Io.Event,
        done: bool = false,
        /// Hook result value (owned by `gpa`).
        reason: ?[]const u8 = null,
        /// Fallback block reason if the dialog closed without returning one.
        refused: ?[]const u8 = null,
    };

    /// Cumulative session usage exposed to `jig.usage`.
    pub const Reporter = struct {
        ctx: *anyopaque,
        fill: *const fn (ctx: *anyopaque, arena: Allocator, status: *widgets.Status) Allocator.Error!void,
    };

    pub fn create(
        gpa: Allocator,
        io: Io,
        builder: *registry.Registry.Builder,
        options: Options,
    ) error{ OutOfMemory, ConcurrencyUnavailable }!*Host {
        const self = try gpa.create(Host);
        errdefer gpa.destroy(self);
        const vm = try lua.Vm.create(gpa, io, options.memory_limit);
        errdefer vm.destroy();
        self.* = .{
            .gpa = gpa,
            .io = io,
            .vm = vm,
            .builder = builder,
            .kept = .init(gpa),
            .scratch = .init(gpa),
            .lua_actor = undefined,
        };
        vm.protect(Host, setUp, self) catch return error.OutOfMemory;
        try self.lua_actor.init(io, vm);
        errdefer self.lua_actor.deinit();
        try self.setSettings(.{});
        try builder.hook(.{ .name = "jig.prompt", .ctx = self, .before_request = addPrompt });
        return self;
    }

    /// Ends Lua tool and hook registration. Call before the core uses the registry.
    /// The selected model, or the one that a new session starts with.
    fn current(self: *const Host) Selector.Current {
        if (self.selector) |selector| return selector.get(selector.ctx);
        return .{ .model = self.start_model, .level = self.start_thinking };
    }

    pub fn freezeRegistration(self: *Host) void {
        self.builder = null;
    }

    pub fn destroy(self: *Host) void {
        self.stopPosted(null);
        self.lua_actor.deinit();
        self.stage = .ending;
        var waits = self.waits.valueIterator();
        while (waits.next()) |wait| if (wait.reason) |reason| self.gpa.free(reason);
        self.waits.deinit(self.gpa);
        self.parse_refs.deinit(self.gpa);
        self.vm.destroy();
        self.kept.deinit();
        self.scratch.deinit();
        self.gpa.destroy(self);
    }

    fn setUp(vm: *lua.Vm, self: *Host) void {
        const state = vm.state;
        c.lua_createtable(state, 0, functions.len + 1);
        inline for (functions) |entry| {
            c.lua_pushlightuserdata(state, self);
            c.lua_pushcclosure(state, entry[1], 1);
            c.lua_setfield(state, -2, entry[0]);
        }
        c.lua_createtable(state, 0, json_functions.len + 1);
        inline for (json_functions) |entry| {
            c.lua_pushlightuserdata(state, self);
            c.lua_pushcclosure(state, entry[1], 1);
            c.lua_setfield(state, -2, entry[0]);
        }
        lua.pushNull(state);
        c.lua_setfield(state, -2, "null");
        c.lua_setfield(state, -2, "json");
        c.lua_createtable(state, 0, ui_functions.len);
        inline for (ui_functions) |entry| {
            c.lua_pushlightuserdata(state, self);
            c.lua_pushcclosure(state, entry[1], 1);
            c.lua_setfield(state, -2, entry[0]);
        }
        c.lua_setfield(state, -2, "ui");
        c.lua_createtable(state, 0, library.fs_functions.len + 1);
        inline for (library.fs_functions) |entry| {
            c.lua_pushlightuserdata(state, self);
            c.lua_pushcclosure(state, entry[1], 1);
            c.lua_setfield(state, -2, entry[0]);
        }
        c.lua_createtable(state, 0, library.path_functions.len);
        inline for (library.path_functions) |entry| {
            c.lua_pushlightuserdata(state, self);
            c.lua_pushcclosure(state, entry[1], 1);
            c.lua_setfield(state, -2, entry[0]);
        }
        c.lua_setfield(state, -2, "path");
        c.lua_setfield(state, -2, "fs");
        c.lua_createtable(state, 0, library.process_functions.len);
        inline for (library.process_functions) |entry| {
            c.lua_pushlightuserdata(state, self);
            c.lua_pushcclosure(state, entry[1], 1);
            c.lua_setfield(state, -2, entry[0]);
        }
        c.lua_setfield(state, -2, "process");
        c.lua_createtable(state, 0, library.crypto_functions.len);
        inline for (library.crypto_functions) |entry| {
            c.lua_pushlightuserdata(state, self);
            c.lua_pushcclosure(state, entry[1], 1);
            c.lua_setfield(state, -2, entry[0]);
        }
        c.lua_setfield(state, -2, "crypto");
        inline for (library.global_functions) |entry| {
            c.lua_pushlightuserdata(state, self);
            c.lua_pushcclosure(state, entry[1], 1);
            c.lua_setglobal(state, entry[0]);
        }
        _ = c.luaL_newmetatable(state, overlay_meta);
        c.lua_createtable(state, 0, 2);
        inline for (.{ .{ "update", overlayUpdate }, .{ "close", overlayClose } }) |entry| {
            c.lua_pushlightuserdata(state, self);
            c.lua_pushcclosure(state, entry[1], 1);
            c.lua_setfield(state, -2, entry[0]);
        }
        c.lua_setfield(state, -2, "__index");
        c.lua_settop(state, -2);
        c.lua_createtable(state, 0, 0);
        self.open_overlays = c.luaL_ref(state, c.LUA_REGISTRYINDEX);
        inline for (.{ span_meta, segment_meta }) |name| {
            _ = c.luaL_newmetatable(state, name);
            c.lua_pushcclosure(state, concat, 0);
            c.lua_setfield(state, -2, "__concat");
            c.lua_settop(state, -2);
        }
        c.lua_createtable(state, 0, 0);
        c.lua_setfield(state, -2, "paths");
        c.lua_createtable(state, 0, 0);
        c.lua_createtable(state, 0, 1);
        c.lua_pushlightuserdata(state, self);
        c.lua_pushcclosure(state, describeTool, 1);
        c.lua_setfield(state, -2, "__index");
        _ = c.lua_setmetatable(state, -2);
        c.lua_setfield(state, -2, "tools");
        c.lua_createtable(state, 0, 2);
        c.lua_pushlightuserdata(state, self);
        c.lua_pushcclosure(state, jigIndex, 1);
        c.lua_setfield(state, -2, "__index");
        c.lua_pushlightuserdata(state, self);
        c.lua_pushcclosure(state, jigNewIndex, 1);
        c.lua_setfield(state, -2, "__newindex");
        _ = c.lua_setmetatable(state, -2);
        c.lua_setglobal(state, "jig");
    }

    /// Where jig keeps things, for `jig.paths`. A place that is null is nil.
    pub const Paths = struct {
        /// The config directory, with `init.lua`.
        config: ?[]const u8 = null,
        /// The directory of the session files.
        sessions: ?[]const u8 = null,
        /// The jig program.
        program: ?[]const u8 = null,
        /// The docs of jig.
        docs: ?[]const u8 = null,
        /// The directory of the data of jig and its extensions.
        data: ?[]const u8 = null,
    };

    /// Sets `jig.paths`, so that Lua code can name the places of jig.
    pub fn setPaths(self: *Host, paths: Paths) error{OutOfMemory}!void {
        var request: PathsRequest = .{ .paths = paths };
        try self.runSetUp(PathsRequest, PathsRequest.body, &request);
    }

    const PathsRequest = struct {
        paths: Paths,

        fn body(vm: *lua.Vm, self: *PathsRequest) void {
            const state = vm.state;
            _ = c.lua_getglobal(state, "jig");
            c.lua_createtable(state, 0, 3);
            inline for (comptime @typeInfo(Paths).@"struct".field_names) |name| {
                if (@field(self.paths, name)) |path| {
                    lua.pushString(state, path);
                    c.lua_setfield(state, -2, name);
                }
            }
            c.lua_setfield(state, -2, "paths");
            c.lua_settop(state, 0);
        }
    };

    /// The settings on `jig` that the core reads after `init.lua` ran.
    pub const Settings = struct {
        /// The names of context files.
        context: []const []const u8 = &.{},
        /// The places of skills, highest priority first.
        skills: []const []const u8 = &.{},
        /// The places of agents, highest priority first.
        agents: []const []const u8 = &.{},
        /// Null: no sandbox.
        sandbox: ?sandbox.Spec = null,
        providers: []const config.ProviderEntry = &.{},
        /// Where the credential of each provider comes from.
        auth: []const auth.Source = &.{},
        /// The model that a new session starts with.
        model: []const u8 = "",
        /// The reasoning level that a new session starts with.
        thinking: models.Level = models.default_level,
        compaction: compaction.Settings = .{},
        /// The MCP servers, sorted by name.
        mcp: []const mcp.Server = &.{},
    };

    /// Puts `defaults` on `jig`, so that `init.lua` sees them and can change them.
    pub fn setSettings(self: *Host, defaults: Settings) error{OutOfMemory}!void {
        self.start_model = try self.kept.allocator().dupe(u8, defaults.model);
        self.start_thinking = defaults.thinking;
        var request: SettingsWrite = .{ .settings = defaults };
        try self.runSetUp(SettingsWrite, SettingsWrite.body, &request);
    }

    const SettingsWrite = struct {
        settings: Settings,

        fn body(vm: *lua.Vm, self: *SettingsWrite) void {
            const state = vm.state;
            _ = c.lua_getglobal(state, "jig");
            pushList(state, self.settings.context);
            c.lua_setfield(state, -2, "context");
            pushList(state, self.settings.skills);
            c.lua_setfield(state, -2, "skills");
            pushList(state, self.settings.agents);
            c.lua_setfield(state, -2, "agents");
            c.lua_createtable(state, 0, 0);
            c.lua_setfield(state, -2, "prompt");
            pushProviders(state, self.settings.providers);
            c.lua_setfield(state, -2, "providers");
            c.lua_createtable(state, 0, @intCast(self.settings.auth.len));
            for (self.settings.auth) |source| {
                lua.pushString(state, source.provider);
                c.lua_createtable(state, 0, 2);
                if (source.command) |command| setString(state, "command", command);
                if (source.env) |name| setString(state, "env", name);
                c.lua_rawset(state, -3);
            }
            c.lua_setfield(state, -2, "auth");
            pushCompaction(state, self.settings.compaction);
            c.lua_setfield(state, -2, "compaction");
            c.lua_createtable(state, 0, 0);
            c.lua_setfield(state, -2, "mcp");
            c.lua_settop(state, 0);
        }

        fn pushCompaction(state: State, settings: compaction.Settings) void {
            c.lua_createtable(state, 0, 6);
            c.lua_pushboolean(state, @intFromBool(settings.auto));
            c.lua_setfield(state, -2, "auto");
            c.lua_pushinteger(state, settings.reserve);
            c.lua_setfield(state, -2, "reserve");
            c.lua_pushinteger(state, settings.keep_recent);
            c.lua_setfield(state, -2, "keep_recent");
            if (settings.model) |model| setString(state, "model", model);
            if (settings.thinking) |level| setString(state, "thinking", @tagName(level));
            if (settings.prompt) |prompt| setString(state, "prompt", prompt);
        }

        fn pushProviders(state: State, providers: []const config.ProviderEntry) void {
            c.lua_createtable(state, 0, @intCast(providers.len));
            for (providers) |entry| {
                lua.pushString(state, entry.name);
                c.lua_createtable(state, 0, 5);
                setString(state, "shape", @tagName(entry.shape));
                setString(state, "url", entry.url);
                if (entry.session_header) |header| setString(state, "session_header", header);
                if (entry.credential_header) |placement| {
                    c.lua_createtable(state, 0, 2);
                    setString(state, "name", placement.name);
                    if (placement.scheme) |scheme| setString(state, "scheme", scheme);
                    c.lua_setfield(state, -2, "credential_header");
                }
                pushOptions(state, "chat_completions", entry.chat_completions);
                pushOptions(state, "responses", entry.responses);
                pushOptions(state, "anthropic", entry.anthropic);
                c.lua_createtable(state, 0, @intCast(entry.headers.len));
                for (entry.headers) |header| {
                    lua.pushString(state, header.name);
                    lua.pushString(state, header.value);
                    c.lua_rawset(state, -3);
                }
                c.lua_setfield(state, -2, "headers");
                c.lua_createtable(state, 0, @intCast(entry.models.len));
                for (entry.models) |model| {
                    lua.pushString(state, model.name);
                    pushModel(state, model);
                    c.lua_rawset(state, -3);
                }
                c.lua_setfield(state, -2, "models");
                if (entry.catalog) |catalog| {
                    c.lua_createtable(state, 0, 3);
                    setString(state, "url", catalog.url);
                    c.lua_createtable(state, 0, @intCast(catalog.headers.len));
                    for (catalog.headers) |header| {
                        lua.pushString(state, header.name);
                        lua.pushString(state, header.value);
                        c.lua_rawset(state, -3);
                    }
                    c.lua_setfield(state, -2, "headers");
                    if (catalog.parse) |parse| {
                        _ = c.lua_rawgeti(state, c.LUA_REGISTRYINDEX, parse);
                        c.lua_setfield(state, -2, "parse");
                    }
                    c.lua_setfield(state, -2, "catalog");
                }
                c.lua_rawset(state, -3);
            }
        }

        fn pushModel(state: State, model: config.Model) void {
            c.lua_createtable(state, 0, 5);
            setString(state, "id", model.id);
            if (model.url) |url| setString(state, "url", url);
            if (model.shape) |shape| setString(state, "shape", @tagName(shape));
            pushOptions(state, "chat_completions", model.chat_completions);
            pushOptions(state, "responses", model.responses);
            pushOptions(state, "anthropic", model.anthropic);
            c.lua_createtable(state, 0, 0);
            inline for (comptime @typeInfo(config.Levels).@"struct".field_names) |level| {
                if (@field(model.levels, level)) |value| setString(state, level, value);
            }
            c.lua_setfield(state, -2, "levels");
            c.lua_pushinteger(state, model.context_window);
            c.lua_setfield(state, -2, "context_window");
            c.lua_pushinteger(state, model.max_output);
            c.lua_setfield(state, -2, "max_output");
            c.lua_pushboolean(state, @intFromBool(model.images));
            c.lua_setfield(state, -2, "images");
            if (model.compaction.reserve != null or model.compaction.keep_recent != null) {
                c.lua_createtable(state, 0, 2);
                inline for (comptime @typeInfo(models.CompactionLimits).@"struct".field_names) |name| {
                    if (@field(model.compaction, name)) |value| {
                        c.lua_pushinteger(state, value);
                        c.lua_setfield(state, -2, name);
                    }
                }
                c.lua_setfield(state, -2, "compaction");
            }
            if (model.cost) |cost| {
                c.lua_createtable(state, 0, 4);
                inline for (comptime @typeInfo(models.Cost).@"struct".field_names) |name| {
                    c.lua_pushnumber(state, @field(cost, name));
                    c.lua_setfield(state, -2, name);
                }
                c.lua_setfield(state, -2, "cost");
            }
        }

        /// Sets the field `name` of the table on top to `options`, unless
        /// none of its fields is set.
        fn pushOptions(state: State, comptime name: [:0]const u8, options: anytype) void {
            const fields = comptime @typeInfo(@TypeOf(options)).@"struct".field_names;
            inline for (fields) |field| {
                if (@field(options, field) != null) break;
            } else return;
            c.lua_createtable(state, 0, fields.len);
            inline for (fields) |field| {
                if (@field(options, field)) |value| {
                    c.lua_pushboolean(state, @intFromBool(value));
                    c.lua_setfield(state, -2, field);
                }
            }
            c.lua_setfield(state, -2, name);
        }
    };

    /// What `init.lua` made of the settings on `jig`. A value that cannot
    /// be read gives a notice and its default, except a sandbox, which then
    /// has no rules of the user: a mistake in it must not turn the sandbox off.
    /// The catalog `parse` functions of the result stay valid until the next read.
    pub fn readSettings(self: *Host, arena: Allocator, defaults: Settings) error{OutOfMemory}!Settings {
        var read: SettingsReadAll = .{ .host = self, .arena = arena, .read = defaults };
        try self.runSetUp(SettingsReadAll, SettingsReadAll.body, &read);
        try read.outcome;
        return read.read;
    }

    const SettingsReadAll = struct {
        host: *Host,
        arena: Allocator,
        read: Settings,
        outcome: error{OutOfMemory}!void = {},

        fn body(vm: *lua.Vm, self: *SettingsReadAll) void {
            self.outcome = self.readAll(vm);
        }

        fn readAll(self: *SettingsReadAll, vm: *lua.Vm) error{OutOfMemory}!void {
            const host = self.host;
            for (host.parse_refs.items) |ref| c.luaL_unref(vm.state, c.LUA_REGISTRYINDEX, ref);
            host.parse_refs.clearRetainingCapacity();
            const read = &self.read;
            // A ref that is not kept here stays held until the VM ends.
            defer for (read.providers) |entry| if (entry.catalog) |catalog| if (catalog.parse) |ref| {
                host.parse_refs.append(host.gpa, ref) catch |err| switch (err) {
                    error.OutOfMemory => {},
                };
            };
            read.model = try self.arena.dupe(u8, host.start_model);
            read.thinking = host.start_thinking;
            inline for (comptime @typeInfo(Settings).@"struct".field_names) |name| {
                if (comptime std.mem.eql(u8, name, "model") or std.mem.eql(u8, name, "thinking")) continue;
                var request: SettingsRead(name) = .{ .arena = self.arena, .into = read };
                vm.protect(SettingsRead(name), SettingsRead(name).body, &request) catch {
                    const message = vm.takeMessage();
                    if (comptime std.mem.eql(u8, name, "sandbox")) {
                        read.sandbox = .{};
                        try host.note(.err, "{s}; the sandbox has no rules", .{message});
                    } else {
                        try host.note(.err, "{s}", .{message});
                    }
                };
            }
        }
    };

    fn SettingsRead(comptime name: []const u8) type {
        return struct {
            arena: Allocator,
            into: *Settings,

            const who = "jig." ++ name;

            const Self = @This();

            fn body(vm: *lua.Vm, self: *Self) void {
                const state = vm.state;
                _ = c.lua_getglobal(state, "jig");
                const kind = c.lua_getfield(state, -1, name ++ "");
                const index = c.lua_gettop(state);
                const field = &@field(self.into, name);
                switch (@TypeOf(field.*)) {
                    ?sandbox.Spec => field.* = if (kind == c.LUA_TNIL)
                        null
                    else
                        readSandbox(state, self.arena, index),
                    []const config.ProviderEntry => field.* = if (kind == c.LUA_TNIL)
                        &.{}
                    else
                        readProviders(state, self.arena, index),
                    []const auth.Source => field.* = if (kind == c.LUA_TNIL)
                        &.{}
                    else
                        readSources(state, self.arena, index),
                    []const []const u8 => field.* = readList(state, self.arena, index, kind) orelse
                        lua.raise(state, who ++ " must be a list of strings", .{}),
                    []const mcp.Server => field.* = if (kind == c.LUA_TNIL)
                        &.{}
                    else
                        readServers(state, self.arena, index),
                    compaction.Settings => field.* = switch (kind) {
                        c.LUA_TNIL => .{},
                        c.LUA_TTABLE => readAt(state, self.arena, index, compaction.Settings, who),
                        else => lua.raise(state, who ++ " must be a table", .{}),
                    },
                    else => comptime unreachable,
                }
            }
        };
    }

    /// Parses the sandbox table at stack `index` (base rules plus per-command rules).
    fn readSandbox(state: State, arena: Allocator, index: c_int) sandbox.Spec {
        if (c.lua_type(state, index) != c.LUA_TTABLE) lua.raise(state, "jig.sandbox must be a table", .{});
        // The rules without `commands`, which is a table by name.
        const rules = copyWithout(state, index, "commands");
        var spec = readAt(state, arena, rules, sandbox.Spec, "jig.sandbox");
        c.lua_settop(state, -2);
        switch (c.lua_getfield(state, index, "commands")) {
            c.LUA_TNIL => {},
            c.LUA_TTABLE => spec.commands = readCommands(state, arena, c.lua_gettop(state)),
            else => lua.raise(state, "jig.sandbox.commands must be a table of commands by name", .{}),
        }
        c.lua_settop(state, -2);
        return spec;
    }

    /// The table of commands at `index`, sorted by name.
    fn readCommands(state: State, arena: Allocator, index: c_int) []const sandbox.Command {
        var commands: std.ArrayList(sandbox.Command) = .empty;
        c.lua_pushnil(state);
        while (c.lua_next(state, index) != 0) : (c.lua_settop(state, -2)) {
            const name = keyAt(state, arena, -2, "jig.sandbox.commands");
            if (name.len == 0 or std.mem.findScalar(u8, name, '/') != null) {
                lua.raise(state, "jig.sandbox.commands: {s} is not the name of a command", .{name});
            }
            const who = arena.print("jig.sandbox.commands.{s}", .{name}) catch outOfMemory(state);
            const decision = readDecision(state, arena, c.lua_gettop(state), name, who, true);
            commands.append(arena, .{ .name = name, .decision = decision }) catch outOfMemory(state);
        }
        std.sort.heap(sandbox.Command, commands.items, {}, struct {
            fn lessThan(_: void, a: sandbox.Command, b: sandbox.Command) bool {
                return std.mem.order(u8, a.name, b.name) == .lt;
            }
        }.lessThan);
        return commands.items;
    }

    /// The decision for the command `name` at `index`, which a function of
    /// the sandbox returned when `entry` is false.
    fn readDecision(
        state: State,
        arena: Allocator,
        index: c_int,
        name: []const u8,
        who: []const u8,
        entry: bool,
    ) sandbox.Decision {
        switch (c.lua_type(state, index)) {
            c.LUA_TNIL => if (!entry) return .{ .rules = .{} },
            c.LUA_TSTRING => {
                const word = lua.string(state, index).?;
                if (std.mem.eql(u8, word, "deny")) return .{ .deny = plainDeny(state, arena, name) };
                if (std.mem.eql(u8, word, "ask")) return .{ .ask = .{} };
            },
            c.LUA_TFUNCTION => if (entry) {
                c.lua_pushvalue(state, index);
                return .{ .function = @intCast(c.luaL_ref(state, c.LUA_REGISTRYINDEX)) };
            },
            c.LUA_TTABLE => {
                const first = if (c.lua_rawgeti(state, index, 1) == c.LUA_TSTRING) lua.string(state, -1).? else "";
                c.lua_settop(state, -2);
                if (std.mem.eql(u8, first, "deny")) {
                    defer c.lua_settop(state, -2);
                    const Deny = struct { reason: ?[]const u8 = null };
                    const given: Deny = switch (c.lua_rawgeti(state, index, 2)) {
                        c.LUA_TNIL => .{},
                        c.LUA_TTABLE => readAt(state, arena, c.lua_gettop(state), Deny, who),
                        else => lua.raise(
                            state,
                            "{s}: a deny takes a table such as {{ reason = \"...\" }} after it",
                            .{who},
                        ),
                    };
                    return .{ .deny = given.reason orelse plainDeny(state, arena, name) };
                }
                if (std.mem.eql(u8, first, "ask")) {
                    defer c.lua_settop(state, -2);
                    return switch (c.lua_rawgeti(state, index, 2)) {
                        c.LUA_TNIL => .{ .ask = .{} },
                        c.LUA_TTABLE => .{ .ask = readRules(state, arena, c.lua_gettop(state), who) },
                        else => lua.raise(state, "{s}: an ask takes a table of rules after it", .{who}),
                    };
                }
                return .{ .rules = readRules(state, arena, index, who) };
            },
            else => {},
        }
        if (entry) {
            lua.raise(
                state,
                "{s} must be a table of rules, \"deny\", {{ \"deny\", {{ reason = ... }} }}, " ++
                    "\"ask\", {{ \"ask\", rules }} or a function",
                .{who},
            );
        }
        lua.raise(
            state,
            "{s} must be nil, a table of rules, \"deny\", {{ \"deny\", {{ reason = ... }} }}, " ++
                "\"ask\", {{ \"ask\", rules }}, an overlay, or {{ overlay, rules }}",
            .{who},
        );
    }

    fn plainDeny(state: State, arena: Allocator, name: []const u8) []const u8 {
        return arena.print("the sandbox does not run {s}", .{name}) catch outOfMemory(state);
    }

    fn readRules(state: State, arena: Allocator, index: c_int, who: []const u8) sandbox.Spec {
        if (c.lua_getfield(state, index, "commands") != c.LUA_TNIL) {
            lua.raise(state, "{s}: a command has no commands of its own", .{who});
        }
        c.lua_settop(state, -2);
        return readAt(state, arena, index, sandbox.Spec, who);
    }

    /// The table of MCP servers at `index`, sorted by name.
    fn readServers(state: State, arena: Allocator, index: c_int) []const mcp.Server {
        if (c.lua_type(state, index) != c.LUA_TTABLE) {
            lua.raise(state, "jig.mcp must be a table of servers by name", .{});
        }

        const OAuthFields = struct {
            client_id: ?[]const u8 = null,
            client_secret: ?[]const u8 = null,
            scopes: ?[]const []const u8 = null,
        };
        const Fields = struct {
            url: ?[]const u8 = null,
            headers: ?std.json.ArrayHashMap([]const u8) = null,
            oauth: ?OAuthFields = null,
            command: ?[]const []const u8 = null,
            env: ?std.json.ArrayHashMap([]const u8) = null,
            cwd: ?[]const u8 = null,
            sandbox: ?std.json.Value = null,
            tools: ?[]const []const u8 = null,
        };

        var servers: std.ArrayList(mcp.Server) = .empty;
        c.lua_pushnil(state);
        while (c.lua_next(state, index) != 0) : (c.lua_settop(state, -2)) {
            const at = c.lua_gettop(state);
            const name = keyAt(state, arena, at - 1, "jig.mcp");
            const who = arena.print("jig.mcp.{s}", .{name}) catch outOfMemory(state);
            if (name.len == 0) lua.raise(state, "jig.mcp: a server needs a name", .{});
            if (c.lua_type(state, at) != c.LUA_TTABLE) lua.raise(state, "{s} must be a table", .{who});
            const fields = readAt(state, arena, at, Fields, who);
            if (fields.url != null and fields.command != null) {
                lua.raise(state, "{s}: give either url or command, not both", .{who});
            }
            if (fields.command) |cmd| {
                if (cmd.len == 0) lua.raise(state, "{s}.command must not be empty", .{who});
                if (fields.headers != null or fields.oauth != null) {
                    lua.raise(state, "{s}: headers and oauth apply only to HTTP MCP servers", .{who});
                }
                const sb_mode = readMcpSandbox(state, arena, at, who);
                servers.append(arena, .{
                    .name = name,
                    .transport = .{ .stdio = .{
                        .command = cmd,
                        .env = headersOf(state, arena, fields.env),
                        .cwd = fields.cwd,
                        .sandbox = sb_mode,
                    } },
                    .tools = fields.tools,
                }) catch outOfMemory(state);
            } else if (fields.url) |url| {
                if (fields.env != null or fields.cwd != null or fields.sandbox != null) {
                    lua.raise(state, "{s}: env, cwd, and sandbox apply only to stdio MCP servers", .{who});
                }
                const oauth_cfg: mcp.OAuthConfig = if (fields.oauth) |cfg| .{
                    .client_id = cfg.client_id,
                    .client_secret = cfg.client_secret,
                    .scopes = cfg.scopes orelse &.{},
                } else .{};
                servers.append(arena, .{
                    .name = name,
                    .transport = .{ .http = .{
                        .url = url,
                        .headers = headersOf(state, arena, fields.headers),
                        .oauth = oauth_cfg,
                    } },
                    .tools = fields.tools,
                }) catch outOfMemory(state);
            } else {
                lua.raise(state, "{s} needs a url or command", .{who});
            }
        }
        std.sort.heap(mcp.Server, servers.items, {}, struct {
            fn lessThan(_: void, a: mcp.Server, b: mcp.Server) bool {
                return std.mem.order(u8, a.name, b.name) == .lt;
            }
        }.lessThan);
        return servers.items;
    }

    fn readMcpSandbox(state: State, arena: Allocator, index: c_int, who: []const u8) mcp.SandboxMode {
        const kind = c.lua_getfield(state, index, "sandbox");
        defer c.lua_settop(state, -2);
        return switch (kind) {
            c.LUA_TNIL => .inherit,
            c.LUA_TBOOLEAN => if (c.lua_toboolean(state, -1) != 0) .inherit else .disabled,
            c.LUA_TTABLE => .{ .rules = readRules(
                state,
                arena,
                c.lua_gettop(state),
                arena.print("{s}.sandbox", .{who}) catch outOfMemory(state),
            ) },
            else => lua.raise(state, "{s}.sandbox must be a boolean or a table of sandbox rules", .{who}),
        };
    }

    /// The table of providers at `index`, in no order.
    fn readProviders(state: State, arena: Allocator, index: c_int) []const config.ProviderEntry {
        if (c.lua_type(state, index) != c.LUA_TTABLE) {
            lua.raise(state, "jig.providers must be a table of providers by name", .{});
        }

        const Fields = struct {
            shape: models.Shape = .chat_completions,
            url: []const u8,
            session_header: ?[]const u8 = null,
            headers: ?std.json.ArrayHashMap([]const u8) = null,
            credential_header: ?models.CredentialHeader = null,
            chat_completions: models.ChatCompletionsOptions = .{},
            responses: models.ResponsesOptions = .{},
            anthropic: models.AnthropicOptions = .{},
            models: ?std.json.Value = null,
        };

        var providers: std.ArrayList(config.ProviderEntry) = .empty;
        c.lua_pushnil(state);
        while (c.lua_next(state, index) != 0) {
            const at = c.lua_gettop(state);
            const name = keyAt(state, arena, at - 1, "jig.providers");
            const who = arena.print("jig.providers.{s}", .{name}) catch outOfMemory(state);
            if (c.lua_type(state, at) != c.LUA_TTABLE) lua.raise(state, "{s} must be a table", .{who});
            const catalog = readCatalog(state, arena, at, who);
            const fields = readAt(state, arena, copyWithout(state, at, "catalog"), Fields, who);
            providers.append(arena, .{
                .name = name,
                .shape = fields.shape,
                .url = fields.url,
                .session_header = fields.session_header,
                .headers = headersOf(state, arena, fields.headers),
                .credential_header = fields.credential_header,
                .chat_completions = fields.chat_completions,
                .responses = fields.responses,
                .anthropic = fields.anthropic,
                .models = readModels(state, arena, at, who),
                .catalog = catalog,
            }) catch outOfMemory(state);
            c.lua_settop(state, at - 1);
        }
        return providers.items;
    }

    fn readModels(state: State, arena: Allocator, owner: c_int, provider_who: []const u8) []const config.Model {
        const table_who = arena.print("{s}.models", .{provider_who}) catch outOfMemory(state);
        if (c.lua_getfield(state, owner, "models") == c.LUA_TNIL) return &.{};
        return readModelTable(state, arena, c.lua_gettop(state), table_who);
    }

    /// The table of models by name at `table`.
    fn readModelTable(state: State, arena: Allocator, table: c_int, table_who: []const u8) []const config.Model {
        const Fields = struct {
            id: ?[]const u8 = null,
            url: ?[]const u8 = null,
            shape: ?models.Shape = null,
            chat_completions: models.ChatCompletionsOptions = .{},
            responses: models.ResponsesOptions = .{},
            anthropic: models.AnthropicOptions = .{},
            levels: config.Levels = .{},
            context_window: u32 = 0,
            max_output: u32 = (config.Model{ .name = "", .id = "" }).max_output,
            compaction: models.CompactionLimits = .{},
            cost: ?models.Cost = null,
            images: bool = false,
        };
        if (c.lua_type(state, table) != c.LUA_TTABLE) {
            lua.raise(state, "{s} must be a table of models by name", .{table_who});
        }
        var list: std.ArrayList(config.Model) = .empty;
        c.lua_pushnil(state);
        while (c.lua_next(state, table) != 0) {
            const at = c.lua_gettop(state);
            const name = keyAt(state, arena, at - 1, table_who);
            const who = arena.print("{s}.{s}", .{ table_who, name }) catch outOfMemory(state);
            if (c.lua_type(state, at) != c.LUA_TTABLE) lua.raise(state, "{s} must be a table", .{who});
            const fields = readAt(state, arena, at, Fields, who);
            list.append(arena, .{
                .name = name,
                .id = fields.id orelse name,
                .url = fields.url,
                .shape = fields.shape,
                .chat_completions = fields.chat_completions,
                .responses = fields.responses,
                .anthropic = fields.anthropic,
                .levels = fields.levels,
                .context_window = fields.context_window,
                .max_output = fields.max_output,
                .compaction = fields.compaction,
                .cost = fields.cost,
                .images = fields.images,
            }) catch outOfMemory(state);
            c.lua_settop(state, at - 1);
        }
        return list.items;
    }

    fn readCatalog(state: State, arena: Allocator, provider_at: c_int, provider_who: []const u8) ?config.Catalog {
        const who = arena.print("{s}.catalog", .{provider_who}) catch outOfMemory(state);
        const kind = c.lua_getfield(state, provider_at, "catalog");
        const at = c.lua_gettop(state);
        defer c.lua_settop(state, at - 1);
        if (kind == c.LUA_TNIL) return null;
        if (kind != c.LUA_TTABLE) lua.raise(state, "{s} must be a table", .{who});
        const Fields = struct { url: []const u8, headers: ?std.json.ArrayHashMap([]const u8) = null };
        const fields = readAt(state, arena, copyWithout(state, at, "parse"), Fields, who);
        const parse: ?i32 = switch (c.lua_getfield(state, at, "parse")) {
            c.LUA_TNIL => null,
            c.LUA_TFUNCTION => c.luaL_ref(state, c.LUA_REGISTRYINDEX),
            else => lua.raise(state, "{s}: parse must be a function", .{who}),
        };
        return .{ .url = fields.url, .headers = headersOf(state, arena, fields.headers), .parse = parse };
    }

    fn headersOf(state: State, arena: Allocator, given: ?std.json.ArrayHashMap([]const u8)) []const config.Header {
        const map = (given orelse return &.{}).map;
        const headers = arena.alloc(config.Header, map.count()) catch outOfMemory(state);
        for (headers, map.keys(), map.values()) |*header, key, value| header.* = .{ .name = key, .value = value };
        return headers;
    }

    /// A shallow copy of the table at `index` without the field `key`, on
    /// top of the stack. Returns its index.
    fn copyWithout(state: State, index: c_int, key: []const u8) c_int {
        c.lua_createtable(state, 0, 4);
        const copy = c.lua_gettop(state);
        c.lua_pushnil(state);
        while (c.lua_next(state, index) != 0) {
            if (c.lua_type(state, -2) == c.LUA_TSTRING and std.mem.eql(u8, lua.string(state, -2).?, key)) {
                c.lua_settop(state, -2);
                continue;
            }
            c.lua_pushvalue(state, -2);
            c.lua_rotate(state, -2, 1);
            c.lua_rawset(state, copy);
        }
        return copy;
    }

    /// The models that the function `function` makes of the decoded `body`
    /// of a catalog, from any task. With `error.Invalid`, `reason` tells why.
    pub fn parseCatalog(
        self: *Host,
        arena: Allocator,
        function: i32,
        body: []const u8,
        reason: *[]const u8,
    ) error{ Invalid, OutOfMemory }![]const config.Model {
        const span = trace.begin("lua.catalog");
        defer span.end();
        // Each level of nesting takes native stack when Lua gets the value.
        if (depth(body) > max_catalog_depth) {
            reason.* = std.fmt.comptimePrint("it is nested deeper than {d} levels", .{max_catalog_depth});
            return error.Invalid;
        }
        const value = std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                reason.* = "it is not JSON";
                return error.Invalid;
            },
        };
        var run: CatalogRun = .{ .arena = arena, .function = function, .value = value };
        var work: Job = undefined;
        work.init(self, .rule, null);
        defer work.deinit();
        self.runBody(&work, CatalogRun, CatalogRun.body, &run) catch {
            reason.* = try arena.dupe(u8, work.message());
            return error.Invalid;
        };
        return run.models;
    }

    const max_catalog_depth = 64;

    /// How deep the arrays and objects of the JSON `text` nest.
    fn depth(text: []const u8) usize {
        var deepest: usize = 0;
        var now: usize = 0;
        var in_string = false;
        var escaped = false;
        for (text) |byte| {
            if (in_string) {
                if (escaped) {
                    escaped = false;
                } else if (byte == '\\') {
                    escaped = true;
                } else if (byte == '"') {
                    in_string = false;
                }
                continue;
            }
            switch (byte) {
                '"' => in_string = true,
                '[', '{' => {
                    now += 1;
                    deepest = @max(deepest, now);
                },
                ']', '}' => now -|= 1,
                else => {},
            }
        }
        return deepest;
    }

    const CatalogRun = struct {
        arena: Allocator,
        function: i32,
        value: std.json.Value,
        models: []const config.Model = &.{},

        fn body(vm: *lua.Vm, self: *CatalogRun) void {
            const state = vm.state;
            _ = c.lua_rawgeti(state, c.LUA_REGISTRYINDEX, self.function);
            lua.pushJson(state, self.value);
            if (c.lua_pcallk(state, 1, 1, 0, 0, null) != c.LUA_OK) {
                lua.raise(state, "catalog.parse: {s}", .{lua.string(state, -1) orelse "an error that is no text"});
            }
            self.models = readModelTable(state, self.arena, c.lua_gettop(state), "catalog.parse()");
        }
    };

    /// The table of auth sources at `index`, in no order.
    fn readSources(state: State, arena: Allocator, index: c_int) []const auth.Source {
        if (c.lua_type(state, index) != c.LUA_TTABLE) {
            lua.raise(state, "jig.auth must be a table of providers by name", .{});
        }
        const Fields = struct { command: ?[]const u8 = null, env: ?[]const u8 = null };
        var sources: std.ArrayList(auth.Source) = .empty;
        c.lua_pushnil(state);
        while (c.lua_next(state, index) != 0) {
            const at = c.lua_gettop(state);
            const name = keyAt(state, arena, at - 1, "jig.auth");
            const who = arena.print("jig.auth.{s}", .{name}) catch outOfMemory(state);
            if (c.lua_type(state, at) != c.LUA_TTABLE) lua.raise(state, "{s} must be a table", .{who});
            const fields = readAt(state, arena, at, Fields, who);
            sources.append(
                arena,
                .{ .provider = name, .command = fields.command, .env = fields.env },
            ) catch outOfMemory(state);
            c.lua_settop(state, at - 1);
        }
        return sources.items;
    }

    fn keyAt(state: State, arena: Allocator, index: c_int, who: []const u8) []const u8 {
        if (c.lua_type(state, index) != c.LUA_TSTRING) lua.raise(state, "{s}: a name must be a string", .{who});
        return arena.dupe(u8, lua.string(state, index).?) catch outOfMemory(state);
    }

    fn readList(state: State, arena: Allocator, index: c_int, kind: c_int) ?[]const []const u8 {
        if (kind == c.LUA_TNIL) return &.{};
        if (kind != c.LUA_TTABLE) return null;
        const items = arena.alloc([]const u8, c.lua_rawlen(state, index)) catch outOfMemory(state);
        for (items, 1..) |*item, position| {
            if (c.lua_rawgeti(state, index, @intCast(position)) != c.LUA_TSTRING) return null;
            item.* = arena.dupe(u8, lua.string(state, -1).?) catch outOfMemory(state);
            c.lua_settop(state, index);
        }
        return items;
    }

    /// Makes `require` look for modules in each of `dirs`, the first one winning.
    pub fn setModuleDirs(self: *Host, dirs: []const []const u8) error{OutOfMemory}!void {
        var request: PathRequest = .{ .dirs = dirs };
        try self.runSetUp(PathRequest, PathRequest.body, &request);
    }

    const PathRequest = struct {
        dirs: []const []const u8,

        fn body(vm: *lua.Vm, self: *PathRequest) void {
            const state = vm.state;
            _ = c.lua_getglobal(state, "package");
            var buffer: c.luaL_Buffer = undefined;
            c.luaL_buffinit(state, &buffer);
            for (self.dirs, 0..) |dir, index| {
                if (index > 0) c.luaL_addstring(&buffer, ";");
                for ([_][]const u8{ "/?.lua;", "/?/init.lua" }) |pattern| {
                    c.luaL_addlstring(&buffer, dir.ptr, dir.len);
                    c.luaL_addlstring(&buffer, pattern.ptr, pattern.len);
                }
            }
            c.luaL_pushresult(&buffer);
            c.lua_setfield(state, -2, "path");
        }
    };

    /// Loads and runs the Lua file at `path`. Missing files are ignored. Errors
    /// emit a notice while preserving earlier registrations.
    pub fn loadFile(self: *Host, path: []const u8) error{OutOfMemory}!void {
        const span = trace.begin("lua.load");
        defer span.end();
        const source = Io.Dir.cwd().readFileAlloc(
            self.io,
            path,
            self.gpa,
            .limited(16 * 1024 * 1024),
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.FileNotFound => return,
            else => return self.note(.err, "cannot read {s}: {t}", .{ path, err }),
        };
        defer self.gpa.free(source);
        // A message names the file and not the long path to it.
        const name = try self.gpa.printSentinel("@{s}", .{Io.Dir.path.basename(path)}, 0);
        defer self.gpa.free(name);
        try self.loadSource(source, name);
    }

    /// Runs Lua code. `name` is how a message names it: a file name after
    /// `@`, or a description after `=`.
    pub fn loadSource(self: *Host, source: []const u8, name: [:0]const u8) error{OutOfMemory}!void {
        var run: SourceRun = .{ .source = source, .name = name };
        var work: Job = undefined;
        work.init(self, .task, null);
        defer work.deinit();
        work.request.ctx = &run;
        work.request.start = SourceRun.start;
        self.lua_actor.call(&work.request);
        if (work.request.failure != null) try self.note(.err, "{s}", .{work.message()});
    }

    const SourceRun = struct {
        source: []const u8,
        name: [:0]const u8,

        fn start(ctx: *anyopaque, state: State) ?u16 {
            const self: *SourceRun = @ptrCast(@alignCast(ctx));
            if (c.luaL_loadbufferx(state, self.source.ptr, self.source.len, self.name.ptr, "t") != c.LUA_OK) {
                _ = c.lua_error(state);
            }
            return 0;
        }
    };

    /// The rows of the footer that `jig.ui.footer` makes of `status`, in
    /// `arena`. Waits for the Lua VM. Returns null on failure and reports
    /// the error if it differs from the last one.
    pub fn footer(self: *Host, arena: Allocator, status: widgets.Status) ?widgets.Made([]const widgets.Row) {
        var run: WidgetRun = .{ .arena = arena, .status = status, .kind = .footer };
        if (!self.makeWidget(&run)) return null;
        return .{ .content = run.rows, .expires_ms = run.expires_ms };
    }

    /// The top and the bottom border of the editor that `jig.ui.editor`
    /// makes of `status`, like `footer`.
    pub fn editor(self: *Host, arena: Allocator, status: widgets.Status) ?widgets.Made([2]widgets.Row) {
        var run: WidgetRun = .{ .arena = arena, .status = status, .kind = .editor };
        if (!self.makeWidget(&run)) return null;
        return .{ .content = run.borders, .expires_ms = run.expires_ms };
    }

    fn makeWidget(self: *Host, run: *WidgetRun) bool {
        run.session = self.session;
        var work: Job = undefined;
        work.init(self, .render, null);
        defer work.deinit();
        self.runBody(&work, WidgetRun, WidgetRun.body, run) catch {
            const message = work.message();
            const hash = std.hash.Wyhash.hash(0, message) | 1;
            if (hash != self.failures.get(run.kind)) {
                self.failures.set(run.kind, hash);
                self.tell(.err, message);
            }
            return false;
        };
        self.failures.set(run.kind, 0);
        return true;
    }

    /// Dispatches key-bound Lua functions asynchronously.
    pub fn caller(self: *Host) actions.Caller {
        return .{ .ctx = self, .call = callBound, .stop = stopKeys };
    }

    fn callBound(ctx: *anyopaque, function: i32, args_json: []const u8, ended: Ended) error{OutOfMemory}!void {
        const self: *Host = @ptrCast(@alignCast(ctx));
        const posted = try Posted.create(self, null, ended);
        errdefer posted.destroy();
        const arena = posted.work.scratch.allocator();
        posted.run = .{ .key = .{
            .host = self,
            .function = function,
            .args_json = try arena.dupe(u8, args_json),
            .arena = arena,
        } };
        self.post(posted, BoundRun, &posted.run.key);
    }

    fn stopKeys(ctx: *anyopaque) void {
        const self: *Host = @ptrCast(@alignCast(ctx));
        self.stopPosted(.key);
    }

    /// Dispatches user events for Lua-created overlays.
    pub fn overlayHandler(self: *Host) overlays.Handler {
        return .{ .ctx = self, .deliver = deliverEvent };
    }

    fn deliverEvent(ctx: *anyopaque, event: overlays.Event, ended: Ended) error{OutOfMemory}!void {
        const self: *Host = @ptrCast(@alignCast(ctx));
        errdefer self.refuseWait(event.id, "out of memory");
        const posted = try Posted.create(self, self.abort, ended);
        errdefer posted.destroy();
        const copy = try event.dupe(posted.work.scratch.allocator());
        posted.run = .{ .delivery = .{ .host = self, .event = copy } };
        posted.work.delivering = event.id;
        self.post(posted, DeliverRun, &posted.run.delivery);
    }

    const Posted = struct {
        work: Job,
        node: std.DoublyLinkedList.Node = .{},
        ended: Ended,
        run: union(enum) { key: BoundRun, delivery: DeliverRun },

        fn create(host: *Host, abort: ?*const Abort, ended: Ended) error{OutOfMemory}!*Posted {
            const self = try host.gpa.create(Posted);
            self.* = .{ .work = undefined, .ended = ended, .run = undefined };
            self.work.init(host, .task, abort);
            return self;
        }

        fn destroy(self: *Posted) void {
            const gpa = self.work.host.gpa;
            self.work.deinit();
            gpa.destroy(self);
        }

        fn end(request: *LuaActor.Request) void {
            const work: *Job = @fieldParentPtr("request", request);
            const self: *Posted = @fieldParentPtr("work", work);
            const host = work.host;
            {
                host.posted_lock.lockUncancelable(host.io);
                defer host.posted_lock.unlock(host.io);
                host.posted.remove(&self.node);
            }
            if (request.failure != null) switch (self.run) {
                .key => host.tell(.err, work.message()),
                .delivery => |delivery| host.failedDelivery(delivery.event, work.message()),
            };
            const ended = self.ended;
            self.destroy();
            ended.call();
        }
    };

    fn post(self: *Host, posted: *Posted, comptime T: type, ctx: *anyopaque) void {
        const request = &posted.work.request;
        request.ctx = ctx;
        request.start = T.start;
        request.finish = T.finish;
        request.ended = Posted.end;
        {
            self.posted_lock.lockUncancelable(self.io);
            defer self.posted_lock.unlock(self.io);
            self.posted.append(&posted.node);
        }
        self.lua_actor.post(request);
    }

    fn stopPosted(self: *Host, only: ?std.meta.Tag(@FieldType(Posted, "run"))) void {
        self.posted_lock.lockUncancelable(self.io);
        defer self.posted_lock.unlock(self.io);
        var next = self.posted.first;
        while (next) |node| : (next = node.next) {
            const posted: *Posted = @alignCast(@fieldParentPtr("node", node));
            if (only == null or posted.run == only.?) posted.work.request.cancel.set(self.io);
        }
    }

    fn failedDelivery(self: *Host, event: overlays.Event, message: []const u8) void {
        const hook = self.awaitedBy(event.id);
        // Omit error text for hook dialogs because it may contain tool arguments.
        if (hook) |name| {
            var buffer: [256]u8 = undefined;
            const text = std.mem.print(&buffer, "the dialog of the hook {s} failed", .{name}) catch
                "the dialog of a hook failed";
            self.tell(.err, text);
        } else self.tell(.err, message);
        // Unblock any hook waiting on this overlay.
        if (event.kind == .cancel or hook != null) {
            if (event.kind != .cancel) if (self.overlayer) |overlayer| overlayer.close(overlayer.ctx, event.id);
            var forget: OverlayForget = .{ .host = self, .id = event.id };
            self.vm.protect(OverlayForget, OverlayForget.body, &forget) catch |err| switch (err) {
                // Table deletion does not allocate; only a finalizer can fail.
                error.Lua => _ = self.vm.takeError(),
            };
        }
    }

    fn forgetOverlay(self: *Host, id: u32) void {
        var forget: OverlayForget = .{ .host = self, .id = id };
        var work: Job = undefined;
        work.init(self, .task, null);
        defer work.deinit();
        self.runBody(&work, OverlayForget, OverlayForget.body, &forget) catch |err| switch (err) {
            // Table deletion does not allocate; only a finalizer can fail.
            error.Lua => {},
        };
    }

    const OverlayForget = struct {
        host: *Host,
        id: u32,

        fn body(vm: *lua.Vm, self: *OverlayForget) void {
            self.host.finishOverlay(vm.state, self.id, null, false);
        }
    };

    fn awaitedBy(self: *Host, id: u32) ?[]const u8 {
        self.waits_lock.lockUncancelable(self.io);
        defer self.waits_lock.unlock(self.io);
        const wait = self.waits.get(id) orelse return null;
        return wait.hook;
    }

    /// Removes overlay `id` from `open_overlays` and wakes any waiting hook once.
    /// Must run on the VM actor.
    fn finishOverlay(self: *Host, state: State, id: u32, reason: ?[]const u8, answered: bool) void {
        _ = c.lua_rawgeti(state, c.LUA_REGISTRYINDEX, self.open_overlays);
        c.lua_pushnil(state);
        c.lua_rawseti(state, -2, id);
        c.lua_settop(state, -2);
        self.waits_lock.lockUncancelable(self.io);
        defer self.waits_lock.unlock(self.io);
        const wait = self.waits.getPtr(id) orelse return;
        if (wait.done) return;
        wait.done = true;
        defer wait.answered.set(self.io);
        if (reason) |text| {
            wait.reason = self.gpa.dupe(u8, text) catch {
                wait.refused = "out of memory";
                return;
            };
        } else if (!answered) wait.refused = no_answer;
    }

    const no_answer = "the dialog ended without an answer";

    /// Registers a wait on open overlay `id` for `hook_name`. Returns null on
    /// success, or a refusal reason on failure. Must run on the VM actor.
    fn registerWait(
        self: *Host,
        state: State,
        id: u32,
        hook_name: []const u8,
        answered: *Io.Event,
    ) ?[]const u8 {
        _ = c.lua_rawgeti(state, c.LUA_REGISTRYINDEX, self.open_overlays);
        const open = c.lua_rawgeti(state, -1, id) == c.LUA_TTABLE;
        c.lua_settop(state, -3);
        if (!open) return no_answer;
        const kept: error{ Interrupted, Taken, OutOfMemory }!void = kept: {
            if (self.vm.stopped != null) break :kept error.Interrupted;
            if (self.lua_actor.running.?.stopped != null) break :kept error.Interrupted;
            self.waits_lock.lockUncancelable(self.io);
            defer self.waits_lock.unlock(self.io);
            const entry = self.waits.getOrPut(self.gpa, id) catch |err| break :kept err;
            if (entry.found_existing) break :kept error.Taken;
            entry.value_ptr.* = .{ .hook = hook_name, .answered = answered };
            break :kept {};
        };
        kept catch |err| switch (err) {
            error.Taken => return "another hook waits for this dialog",
            error.Interrupted, error.OutOfMemory => {
                self.closeOverlayOnActor(state, id);
                return if (err == error.Interrupted) "interrupted by the user" else "out of memory";
            },
        };
        return null;
    }

    fn closeOverlayOnActor(self: *Host, state: State, id: u32) void {
        if (self.awaitedBy(id) != null) return;
        if (self.overlayer) |overlayer| overlayer.close(overlayer.ctx, id);
        self.finishOverlay(state, id, null, false);
    }

    /// Waits outside the VM for overlay `id` to resolve and returns its block
    /// reason in `arena` (or null if allowed). Closes the overlay on `stop` or cancel.
    fn awaitOverlay(
        self: *Host,
        arena: Allocator,
        id: u32,
        answered: *Io.Event,
        stop: ?*const Abort,
    ) ?[]const u8 {
        var canceled = false;
        if (stop) |flag| {
            var listener: Abort.Listener = .{ .event = answered };
            flag.listen(self.io, &listener);
            defer flag.unlisten(self.io, &listener);
            answered.wait(self.io) catch |err| switch (err) {
                error.Canceled => canceled = true,
            };
        } else {
            answered.waitUncancelable(self.io);
        }
        const ended = blk: {
            self.waits_lock.lockUncancelable(self.io);
            defer self.waits_lock.unlock(self.io);
            const wait = self.waits.get(id).?;
            if (!wait.done) break :blk null;
            break :blk self.waits.fetchRemove(id).?.value;
        } orelse {
            // Drop before recanceling so `forgetOverlay` runs on the actor.
            self.dropWait(id);
            if (canceled) self.io.recancel();
            return "interrupted by the user";
        };
        if (canceled) self.io.recancel();
        const text = ended.reason orelse return ended.refused;
        defer self.gpa.free(text);
        return arena.dupe(u8, text) catch "out of memory";
    }

    /// Refuses the wait for the overlay `id` with `reason`, from any task.
    fn refuseWait(self: *Host, id: u32, reason: []const u8) void {
        self.waits_lock.lockUncancelable(self.io);
        defer self.waits_lock.unlock(self.io);
        const wait = self.waits.getPtr(id) orelse return;
        if (wait.done) return;
        wait.done = true;
        wait.refused = reason;
        wait.answered.set(self.io);
    }

    /// Closes the overlay `id` and ends its hook's wait. Runs outside the VM.
    fn dropWait(self: *Host, id: u32) void {
        if (self.overlayer) |overlayer| overlayer.close(overlayer.ctx, id);
        self.forgetOverlay(id);
        self.waits_lock.lockUncancelable(self.io);
        defer self.waits_lock.unlock(self.io);
        const ended = self.waits.fetchRemove(id).?.value;
        if (ended.reason) |text| self.gpa.free(text);
    }

    pub fn widgetSource(self: *Host) widgets.Source {
        return .{ .ctx = self, .footerFn = footerOf, .editorFn = editorOf };
    }

    fn footerOf(ctx: ?*anyopaque, arena: Allocator, status: widgets.Status) ?widgets.Made([]const widgets.Row) {
        const self: *Host = @ptrCast(@alignCast(ctx.?));
        return self.footer(arena, status);
    }

    fn editorOf(ctx: ?*anyopaque, arena: Allocator, status: widgets.Status) ?widgets.Made([2]widgets.Row) {
        const self: *Host = @ptrCast(@alignCast(ctx.?));
        return self.editor(arena, status);
    }

    /// Shows one line to the user: at once when the core runs.
    fn tell(self: *Host, level: tools.Notify.Level, text: []const u8) void {
        if (self.sink) |sink| {
            sink.send(sink.ctx, level, text);
        } else {
            self.note(level, "{s}", .{text}) catch {};
        }
    }

    fn note(self: *Host, level: tools.Notify.Level, comptime format: []const u8, args: anytype) error{OutOfMemory}!void {
        const arena = self.kept.allocator();
        try self.notices.append(arena, .{ .level = level, .text = try arena.print(format, args) });
    }

    /// Runs the entries of `jig.sandbox.commands` that are functions, from
    /// any task.
    pub fn judge(self: *Host) shims.Judge {
        return .{ .ctx = self, .decide = judgeRun };
    }

    fn judgeRun(
        ctx: *anyopaque,
        arena: Allocator,
        function: u32,
        check: shims.Check,
        abandoned: *const shims.Abandoned,
    ) Allocator.Error!?sandbox.Decision {
        const self: *Host = @ptrCast(@alignCast(ctx));
        if (abandoned.isSet()) return null;
        var run: SandboxRun = .{ .host = self, .arena = arena, .function = function, .check = check };
        defer {
            if (run.wait) |id| self.dropWait(id);
            if (run.pending_overlay) |id| if (self.awaitedBy(id) == null) {
                if (self.overlayer) |overlayer| overlayer.close(overlayer.ctx, id);
                self.forgetOverlay(id);
            };
        }
        var work: Job = undefined;
        work.init(self, .hook, abandoned);
        defer work.deinit();
        self.runWith(&work, SandboxRun, &run) catch {
            if (work.request.stopped == .interrupted or abandoned.isSet()) return null;
            const message = try commandError(arena, check.command, work.message());
            self.tell(.err, message);
            return .{ .deny = message };
        };
        if (abandoned.isSet()) return null;
        if (work.request.stopped) |stop| {
            if (stop == .interrupted) return null;
            const message = try commandError(arena, check.command, "timed out");
            self.tell(.err, message);
            return .{ .deny = message };
        }
        if (run.wait) |id| {
            run.wait = null;
            const reason = self.awaitOverlay(arena, id, &run.answered, abandoned);
            if (abandoned.isSet()) return null;
            if (reason) |text| return .{ .deny = text };
            return .{ .rules = run.overlay_rules };
        }
        return run.decision;
    }

    fn commandError(arena: Allocator, command: []const u8, detail: []const u8) Allocator.Error![]const u8 {
        const prefix = try arena.print("jig.sandbox.commands.{s}", .{command});
        if (std.mem.startsWith(u8, detail, prefix)) return arena.dupe(u8, detail);
        return arena.print("{s}: {s}", .{ prefix, detail });
    }

    pub fn of(state: State) *Host {
        return @ptrCast(@alignCast(c.lua_touserdata(state, c.lua_upvalueindex(1)).?));
    }
};

fn outOfMemory(state: State) noreturn {
    lua.raise(state, "out of memory", .{});
}

/// Reads string field `key` from the table at `index` into `arena`. Raises a
/// Lua error on type mismatch or when a required field is nil.
fn stringField(
    state: State,
    arena: Allocator,
    index: c_int,
    comptime who: []const u8,
    comptime key: [:0]const u8,
    required: bool,
) ?[]const u8 {
    const kind = c.lua_getfield(state, index, key);
    defer c.lua_settop(state, -2);
    if (kind == c.LUA_TNIL and !required) {
        return null;
    }
    if (kind != c.LUA_TSTRING) {
        lua.raise(state, who ++ ": " ++ key ++ " must be a string", .{});
    }
    return arena.dupe(u8, lua.string(state, -1).?) catch outOfMemory(state);
}

/// `stringField` for human-readable text: bytes that are not UTF-8 become U+FFFD.
fn textField(
    state: State,
    arena: Allocator,
    index: c_int,
    comptime who: []const u8,
    comptime key: [:0]const u8,
    required: bool,
) ?[]const u8 {
    const bytes = stringField(state, arena, index, who, key, required) orelse return null;
    if (std.unicode.utf8ValidateSlice(bytes)) return bytes;
    return arena.print("{f}", .{std.unicode.fmtUtf8(bytes)}) catch outOfMemory(state);
}

/// `stringField` for a value that must be UTF-8.
fn utf8Field(
    state: State,
    arena: Allocator,
    index: c_int,
    comptime who: []const u8,
    comptime key: [:0]const u8,
    required: bool,
) ?[]const u8 {
    const bytes = stringField(state, arena, index, who, key, required) orelse return null;
    if (!std.unicode.utf8ValidateSlice(bytes)) {
        lua.raise(state, who ++ ": " ++ key ++ " must be UTF-8", .{});
    }

    return bytes;
}

/// Reads optional boolean field `key` from the table at `index`. Raises a Lua
/// error when present and not a boolean.
fn boolField(state: State, index: c_int, comptime who: []const u8, comptime key: [:0]const u8) ?bool {
    const kind = c.lua_getfield(state, index, key);
    defer c.lua_settop(state, -2);
    if (kind == c.LUA_TNIL) return null;
    if (kind != c.LUA_TBOOLEAN) {
        lua.raise(state, who ++ ": " ++ key ++ " must be a boolean", .{});
    }
    return c.lua_toboolean(state, -1) != 0;
}

/// A reference to the function in the field `key` of the table at `index`,
/// or null for nil when the field is not required.
fn functionField(state: State, index: c_int, comptime who: []const u8, comptime key: [:0]const u8, required: bool) ?c_int {
    const kind = c.lua_getfield(state, index, key);
    if (kind == c.LUA_TNIL and !required) {
        c.lua_settop(state, -2);
        return null;
    }
    if (kind != c.LUA_TFUNCTION) {
        lua.raise(state, who ++ ": " ++ key ++ " must be a function", .{});
    }
    return c.luaL_ref(state, c.LUA_REGISTRYINDEX);
}

/// The JSON value of `text`, or null when `text` is not JSON. Raises when
/// memory runs out.
fn jsonOrNull(state: State, arena: Allocator, text: []const u8) std.json.Value {
    return std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{}) catch |err| switch (err) {
        error.OutOfMemory => outOfMemory(state),
        else => .null,
    };
}

fn encode(state: State, arena: Allocator, index: c_int, who: []const u8) []const u8 {
    var problem: []const u8 = "";
    return lua.toJson(arena, state, index, &problem) catch |err| switch (err) {
        error.OutOfMemory => outOfMemory(state),
        error.Unsupported => lua.raise(state, "{s}: {s}", .{ who, problem }),
    };
}

const LuaTool = struct {
    host: *Host,
    execute: c_int,
    render_call: ?c_int,
    render_result: ?c_int,
};

fn tool(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    const host = Host.of(state);
    const who = "jig.tool";
    const builder = host.builder orelse lua.raise(state, who ++ ": only available during init", .{});
    const arena = host.kept.allocator();
    c.luaL_checktype(state, 1, c.LUA_TTABLE);

    const name = stringField(state, arena, 1, who, "name", true).?;
    const description = stringField(state, arena, 1, who, "description", false) orelse "";
    const guidelines = guidelines: {
        const kind = c.lua_getfield(state, 1, "prompt");
        defer c.lua_settop(state, -2);
        break :guidelines Host.readList(state, arena, c.lua_gettop(state), kind) orelse
            lua.raise(state, who ++ ": prompt must be a list of strings", .{});
    };
    const parameters = parameters: {
        const kind = c.lua_getfield(state, 1, "parameters");
        defer c.lua_settop(state, -2);
        if (kind == c.LUA_TNIL) {
            break :parameters "{\"type\":\"object\",\"properties\":{}}";
        }
        if (kind != c.LUA_TTABLE) {
            lua.raise(state, who ++ ": parameters must be a table", .{});
        }
        break :parameters encode(state, arena, -1, who);
    };
    const offered = offered: {
        const kind = c.lua_getfield(state, 1, "actions");
        defer c.lua_settop(state, -2);
        if (kind == c.LUA_TNIL) break :offered &.{};
        const bad = who ++ ": actions must be a list of {{ name, label }}";
        if (kind != c.LUA_TTABLE) lua.raise(state, bad, .{});
        const list = arena.alloc(tools.Action, c.lua_rawlen(state, -1)) catch outOfMemory(state);
        for (list, 1..) |*action, index| {
            if (c.lua_rawgeti(state, -1, @intCast(index)) != c.LUA_TTABLE) lua.raise(state, bad, .{});
            defer c.lua_settop(state, -2);
            action.* = .{
                .name = stringField(state, arena, -1, who ++ ".actions", "name", true).?,
                .label = stringField(state, arena, -1, who ++ ".actions", "label", true).?,
            };
        }
        break :offered list;
    };
    const read_only = boolField(state, 1, who, "read_only");
    const kept = arena.create(LuaTool) catch outOfMemory(state);
    kept.* = .{
        .host = host,
        .execute = functionField(state, 1, who, "execute", true).?,
        .render_call = functionField(state, 1, who, "rendercall", false),
        .render_result = functionField(state, 1, who, "renderresult", false),
    };
    builder.register(.{
        .name = name,
        .description = description,
        .parameters_json = parameters,
        .prompt = guidelines,
        .actions = offered,
        .annotations = .{ .read_only = read_only },
        .ctx = kept,
        .execute = runTool,
        .render_call = showCall,
    }) catch outOfMemory(state);
    return 0;
}

const ToolRun = struct {
    host: *Host,
    tool: *const tools.Tool,
    lua_tool: *const LuaTool,
    arena: Allocator,
    args_json: []const u8,
    running: Host.Running,
    text: []const u8 = "",
    is_error: bool = false,
    details_json: []const u8 = "",
    problem: ?[]const u8 = null,
    result: tools.Result = undefined,

    fn start(ctx: *anyopaque, state: State) ?u16 {
        const self: *ToolRun = @ptrCast(@alignCast(ctx));
        const args = std.json.parseFromSliceLeaky(std.json.Value, self.arena, self.args_json, .{}) catch {
            self.problem = "the arguments are not JSON";
            return null;
        };
        _ = c.lua_rawgeti(state, c.LUA_REGISTRYINDEX, self.lua_tool.execute);
        pushBase(state, self.host, self.running.ctx.metadata, 2);
        setTools(state, self.host, self.tool, .execute);
        c.lua_pushlightuserdata(state, self.host);
        c.lua_pushcclosure(state, setActivity, 1);
        c.lua_setfield(state, -2, "activity");
        lua.pushJson(state, args);
        return 2;
    }

    fn finish(ctx: *anyopaque, state: State, results: c_int) void {
        const self: *ToolRun = @ptrCast(@alignCast(ctx));
        if (self.problem != null) return;
        c.lua_settop(state, c.lua_gettop(state) - results + 3);
        if (c.lua_type(state, -1) != c.LUA_TNIL) {
            self.details_json = encode(state, self.arena, -1, "execute");
        }
        self.is_error = c.lua_type(state, -2) != c.LUA_TNIL;
        const shown: c_int = if (self.is_error) -2 else -3;
        if (c.lua_type(state, shown) != c.LUA_TNIL) {
            var len: usize = 0;
            const text = c.luaL_tolstring(state, shown, &len);
            self.text = self.arena.dupe(u8, text[0..len]) catch outOfMemory(state);
        }
        self.result = self.made();
    }

    fn made(self: *ToolRun) tools.Result {
        const host = self.host;
        const arena = self.arena;
        var result = tools.plainResult(arena, self.text, self.is_error);
        result.details_json = self.details_json;
        // Forward images from the last `ctx.tools` call when Lua returns its text unchanged.
        if (self.running.last) |inner| if (inner.is_error == self.is_error and std.mem.eql(u8, inner.text, self.text)) {
            result.images = inner.images;
        };
        switch (Renderer.ofResult(self.tool)) {
            .lua => |renderer| {
                var show: ResultShow = .{
                    .host = host,
                    .function = renderer.function,
                    .of = renderer.of,
                    .arena = arena,
                    .text = self.text,
                    .details_json = self.details_json,
                };
                if (renderWithin(host.vm, ResultShow, ResultShow.body, &show)) {
                    result.summary = show.shown.summary;
                    result.expanded = show.shown.expanded;
                } else |_| host.tell(.err, renderFailure(arena, self.tool.name, "renderresult", host.vm.takeMessage()));
            },
            .tool => |found| if (!self.is_error) {
                const render = found.render_result.?;
                const shown = render(found, arena, self.text, self.details_json) catch tools.RenderedResult{};
                result.summary = shown.summary;
                result.expanded = shown.expanded;
            },
            .none => {},
        }
        return result;
    }
};

/// Runs `body` within the render time limit, even when the request has no
/// limit. When the render runs out of time, the request goes on.
fn renderWithin(vm: *lua.Vm, comptime T: type, comptime body: fn (vm: *lua.Vm, arg: *T) void, arg: *T) lua.Error!void {
    const deadline = vm.deadline;
    const stopped = vm.stopped;
    defer {
        vm.deadline = deadline;
        if (vm.stopped == .timed_out) vm.stopped = stopped;
    }
    const limit = Io.Timestamp.now(vm.io, .awake).addDuration(LuaActor.Kind.render.budget().?);
    vm.deadline = if (deadline) |given| (if (given.compare(.lt, limit)) given else limit) else limit;
    return vm.protect(T, body, arg);
}

const ResultShow = struct {
    host: *const Host,
    function: c_int,
    /// The tool whose function it is.
    of: *const tools.Tool,
    arena: Allocator,
    text: []const u8,
    details_json: []const u8,
    shown: tools.RenderedResult = .{},

    fn body(vm: *lua.Vm, self: *ResultShow) void {
        const state = vm.state;
        _ = c.lua_rawgeti(state, c.LUA_REGISTRYINDEX, self.function);
        pushBase(state, self.host, .{}, 1);
        setTools(state, self.host, self.of, .render_result);
        const details = if (self.details_json.len == 0) .null else std.json.parseFromSliceLeaky(std.json.Value, self.arena, self.details_json, .{}) catch |err| switch (err) {
            error.OutOfMemory => outOfMemory(state),
            else => .null,
        };
        c.lua_createtable(state, 0, 2);
        setString(state, "text", self.text);
        lua.pushJson(state, details);
        c.lua_setfield(state, -2, "details");
        c.lua_callk(state, 2, 2, 0, null);
        const who = "renderresult";
        self.shown = .{
            .summary = returnedContent(state, self.arena, -2, who, .muted) orelse &.{},
            .expanded = returnedContent(state, self.arena, -1, who, .normal) orelse &.{},
        };
    }
};

/// A copy of the text that a render function returned at `index`: a string
/// in `role`, a span or a list of spans. Null for nil; raises for another type.
fn returnedContent(
    state: State,
    arena: Allocator,
    index: c_int,
    comptime who: []const u8,
    role: tools.content.Role,
) ?tools.content.Content {
    switch (c.lua_type(state, index)) {
        c.LUA_TNIL => return null,
        c.LUA_TSTRING, c.LUA_TNUMBER => {
            const text = arena.dupe(u8, lua.string(state, index).?) catch outOfMemory(state);
            return tools.content.role(arena, text, role) catch outOfMemory(state);
        },
        c.LUA_TTABLE => {
            var reader: TreeReader = .{ .arena = arena, .who = who };
            return reader.segment(state, c.lua_absindex(state, index));
        },
        else => lua.raise(state, who ++ " must return text or nil", .{}),
    }
}

/// Renderers of a tool: its own, or for a Lua tool without them those of the
/// tool it took the place of.
const Renderer = union(enum) {
    lua: struct { function: c_int, of: *const tools.Tool },
    tool: *const tools.Tool,
    none,

    fn ofCall(of: *const tools.Tool) Renderer {
        var at: ?*const tools.Tool = of;
        while (at) |found| : (at = found.previous) {
            if (luaTool(found)) |lua_tool| {
                if (lua_tool.render_call) |function| return .{ .lua = .{ .function = function, .of = found } };
            } else return if (found.render_call != null) .{ .tool = found } else .none;
        }
        return .none;
    }

    fn ofResult(of: *const tools.Tool) Renderer {
        var at: ?*const tools.Tool = of;
        while (at) |found| : (at = found.previous) {
            if (luaTool(found)) |lua_tool| {
                if (lua_tool.render_result) |function| return .{ .lua = .{ .function = function, .of = found } };
            } else return if (found.render_result != null) .{ .tool = found } else .none;
        }
        return .none;
    }
};

fn luaTool(of: *const tools.Tool) ?*const LuaTool {
    return if (of.execute == runTool) @ptrCast(@alignCast(of.ctx.?)) else null;
}

fn renderFailure(
    arena: Allocator,
    name: []const u8,
    comptime function: []const u8,
    message: []const u8,
) []const u8 {
    return arena.print(
        "the tool {s} failed in " ++ function ++ ": {s}",
        .{ name, message },
    ) catch "a tool failed in " ++ function;
}

fn runTool(self: *const tools.Tool, ctx: tools.Context, arena: Allocator, args_json: []const u8) tools.Result {
    const lua_tool: *const LuaTool = @ptrCast(@alignCast(self.ctx.?));
    const host = lua_tool.host;
    var run: ToolRun = .{
        .host = host,
        .tool = self,
        .lua_tool = lua_tool,
        .arena = arena,
        .args_json = args_json,
        .running = .{ .ctx = ctx, .arena = arena },
    };
    var work: Host.Job = undefined;
    work.init(host, .task, ctx.abort);
    defer work.deinit();
    work.running = &run.running;
    work.request.ctx = &run;
    work.request.start = ToolRun.start;
    work.request.finish = ToolRun.finish;
    host.lua_actor.call(&work.request);
    // The model gets the traceback too: it may have written the tool.
    if (work.request.failure) |failure| return tools.fail(arena, "{s}", .{failure});
    if (run.problem) |problem| return tools.fail(arena, "{s}: {s}", .{ self.name, problem });
    return run.result;
}

/// Pushes the common hook context to the top of the stack.
fn pushBase(state: State, host: *const Host, run: tools.Context.Metadata, more: c_int) void {
    c.lua_createtable(state, 0, 5 + more);
    pushNow(state, @intCast(@divTrunc(Io.Clock.real.now(host.io).nanoseconds, std.time.ns_per_ms)));
    setString(state, "cwd", host.cwd);
    if (host.session.len > 0) {
        setString(state, "session", host.session);
    }

    if (run.model) |model| {
        setString(state, "model", model);
        if (run.thinking) |level| setString(state, "thinking", level);
        return;
    }

    const current = host.current();
    if (current.model.len > 0) {
        setString(state, "model", current.model);
    }

    if (current.reasons) {
        setString(state, "thinking", @tagName(current.level));
    }
}

/// Sets `now` of the table on top of the stack: Unix time in seconds.
fn pushNow(state: State, ms: i64) void {
    c.lua_pushnumber(state, @as(f64, @floatFromInt(ms)) / std.time.ms_per_s);
    c.lua_setfield(state, -2, "now");
}

/// `ctx.activity(text)`: sets the text of the activity of the run, when the
/// run has one.
fn setActivity(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    const host = Host.of(state);
    var len: usize = 0;
    const text = c.luaL_checklstring(state, 1, &len);
    const work = host.job() orelse lua.raise(state, "ctx.activity works only while the tool runs", .{});
    const running = work.running orelse lua.raise(state, "ctx.activity works only while the tool runs", .{});
    if (running.ctx.activity) |activity| activity.set(activity.ctx, text[0..len]);
    return 0;
}

/// The most calls of `ctx.tools` that run inside each other.
const max_nesting = 16;

/// The function of a tool that a context is for.
const Method = enum {
    execute,
    render_call,
    render_result,

    fn name(self: Method) []const u8 {
        return switch (self) {
            .execute => "execute",
            .render_call => "rendercall",
            .render_result => "renderresult",
        };
    }
};

/// Sets `tools` of the table on top of the stack: `ctx.tools` for `method`
/// of the tool `own`.
fn setTools(state: State, host: *const Host, own: *const tools.Tool, method: Method) void {
    c.lua_createtable(state, 0, 0);
    c.lua_createtable(state, 0, 1);
    c.lua_pushlightuserdata(state, @constCast(host));
    c.lua_pushlightuserdata(state, @constCast(own));
    c.lua_pushinteger(state, @backingInt(method));
    c.lua_pushcclosure(state, findTool, 3);
    c.lua_setfield(state, -2, "__index");
    _ = c.lua_setmetatable(state, -2);
    c.lua_setfield(state, -2, "tools");
}

/// The tool and the method of the closure that runs now, from its upvalues.
fn methodOf(state: State) struct { *const tools.Tool, Method } {
    const target: *const tools.Tool = @ptrCast(@alignCast(c.lua_touserdata(state, c.lua_upvalueindex(2)).?));
    return .{ target, @fromBackingInt(@intCast(c.lua_tointegerx(state, c.lua_upvalueindex(4), null))) };
}

/// `ctx.tools.<name>`: the methods of the tool `name` when the call may use
/// it, else nil. The name of the tool itself gives the tool that it took
/// the place of, whose `execute` runs as part of the same call, without the
/// hooks again.
fn findTool(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    const host = Host.of(state);
    const own: *const tools.Tool = @ptrCast(@alignCast(c.lua_touserdata(state, c.lua_upvalueindex(2)).?));
    const method = c.lua_tointegerx(state, c.lua_upvalueindex(3), null);
    const found = found: {
        const name = lua.string(state, 2) orelse break :found null;
        break :found if (std.mem.eql(u8, name, own.name)) own.previous else host.usable(name);
    };
    const target = found orelse {
        c.lua_pushnil(state);
        return 1;
    };
    c.lua_createtable(state, 0, 3);
    inline for (.{ .{ "execute", executeTool }, .{ "rendercall", renderToolCall }, .{ "renderresult", renderToolResult } }) |entry| {
        c.lua_pushlightuserdata(state, host);
        c.lua_pushlightuserdata(state, @constCast(target));
        c.lua_pushboolean(state, @intFromBool(target == own.previous));
        c.lua_pushinteger(state, method);
        c.lua_pushcclosure(state, entry[1], 4);
        c.lua_setfield(state, -2, entry[0]);
    }
    return 1;
}

/// `ctx.tools.<name>.execute(args)`: runs the tool through the hooks, with
/// nothing of the call in a UI. Returns `text, nil, details`, or `nil, text,
/// details` when the tool failed.
fn executeTool(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    const host = Host.of(state);
    const target, const method = methodOf(state);
    if (method != .execute) {
        lua.raise(
            state,
            "ctx.tools.{s}.execute works only in execute, not in {s}",
            .{ target.name, method.name() },
        );
    }
    const replaced = c.lua_toboolean(state, c.lua_upvalueindex(3)) != 0;
    const work = host.job() orelse lua.raise(state, "ctx.tools works only while the tool runs", .{});
    const running = work.running orelse lua.raise(state, "ctx.tools works only while the tool runs", .{});
    var available = running.ctx.tools orelse lua.raise(state, "ctx.tools works only while the tool runs", .{});
    if (available.depth == max_nesting) lua.raise(state, "ctx.tools.{s}: the calls nest too deep", .{target.name});
    available.depth += 1;
    const nested = work.scratch.allocator().create(NestedCall) catch outOfMemory(state);
    nested.* = .{
        .target = target,
        .replaced = if (replaced) .itself else .through_hooks,
        .ctx = running.ctx,
        .running = running,
        .args = if (c.lua_type(state, 1) <= c.LUA_TNIL) "{}" else encode(state, running.arena, 1, "ctx.tools"),
        .wait = .{ .ctx = nested, .run = NestedCall.run },
    };
    nested.ctx.tools = available;
    nested.ctx.hidden = true;
    return host.lua_actor.wait(state, &nested.wait, executedTool, @intCast(@intFromPtr(nested)));
}

const NestedCall = struct {
    target: *const tools.Tool,
    /// Replaced tools execute directly to avoid re-running hooks.
    replaced: enum { itself, through_hooks },
    ctx: tools.Context,
    running: *Host.Running,
    args: []const u8,
    result: tools.Result = undefined,
    wait: LuaActor.Wait,

    fn run(ctx: *anyopaque, _: Io) void {
        const self: *NestedCall = @ptrCast(@alignCast(ctx));
        const arena = self.running.arena;
        self.result = switch (self.replaced) {
            .itself => self.target.execute(self.target, self.ctx, arena, self.args),
            .through_hooks => self.ctx.tools.?.registry.callTool(self.ctx, arena, self.target, self.args),
        };
    }
};

fn executedTool(state_or_null: ?State, _: c_int, context: c.lua_KContext) callconv(.c) c_int {
    const state = state_or_null.?;
    const nested: *NestedCall = @ptrFromInt(@as(usize, @intCast(context)));
    const result = nested.result;
    const arena = nested.running.arena;
    nested.running.last = result;
    const details = if (result.details_json.len == 0) .null else jsonOrNull(state, arena, result.details_json);
    if (result.is_error) c.lua_pushnil(state);
    lua.pushString(state, result.text);
    if (!result.is_error) c.lua_pushnil(state);
    lua.pushJson(state, details);
    return 3;
}

/// `ctx.tools.<name>.rendercall(args)`: how the tool shows a call with
/// `args`.
fn renderToolCall(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    const host = Host.of(state);
    const target, _ = methodOf(state);
    const who = "rendercall";
    const work = host.job() orelse lua.raise(state, "ctx.tools works only while the call runs or shows", .{});
    if (work.running == null and work.rendering == null) {
        lua.raise(state, "ctx.tools works only while the call runs or shows", .{});
    }
    const arena = work.scratch.allocator();
    switch (Renderer.ofCall(target)) {
        .lua => |renderer| {
            _ = c.lua_rawgeti(state, c.LUA_REGISTRYINDEX, renderer.function);
            pushBase(state, host, .{}, 1);
            setTools(state, host, renderer.of, .render_call);
            c.lua_pushvalue(state, 1);
            c.lua_callk(state, 2, 2, 0, null);
            return 2;
        },
        .tool => |found| {
            const args = if (c.lua_type(state, 1) <= c.LUA_TNIL) "{}" else encode(state, arena, 1, who);
            const shown = (found.render_call.?(found, host.renderContext(), arena, args) catch outOfMemory(state)) orelse return 0;
            pushContent(state, shown.summary);
            pushShown(state, shown.expanded);
            return 2;
        },
        .none => {
            const args = if (c.lua_type(state, 1) <= c.LUA_TNIL) "{}" else encode(state, arena, 1, who);
            pushContent(state, (rawCall(arena, args) catch outOfMemory(state)).summary);
            return 1;
        },
    }
}

/// `ctx.tools.<name>.renderresult(result)`: how the tool shows a result
/// that did not fail, `{ text, details }`.
fn renderToolResult(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    const host = Host.of(state);
    const target, _ = methodOf(state);
    const who = "renderresult";
    const work = host.job() orelse lua.raise(state, "ctx.tools works only while the call runs or shows", .{});
    if (work.running == null and work.rendering == null) {
        lua.raise(state, "ctx.tools works only while the call runs or shows", .{});
    }
    const arena = work.scratch.allocator();
    c.luaL_checktype(state, 1, c.LUA_TTABLE);
    switch (Renderer.ofResult(target)) {
        .lua => |renderer| {
            _ = c.lua_rawgeti(state, c.LUA_REGISTRYINDEX, renderer.function);
            pushBase(state, host, .{}, 1);
            setTools(state, host, renderer.of, .render_result);
            c.lua_pushvalue(state, 1);
            c.lua_callk(state, 2, 2, 0, null);
            return 2;
        },
        .tool => |found| {
            const text = stringField(state, arena, 1, who ++ ": result", "text", true).?;
            const details = if (c.lua_getfield(state, 1, "details") <= c.LUA_TNIL) "" else encode(state, arena, -1, who);
            const shown = found.render_result.?(found, arena, text, details) catch outOfMemory(state);
            pushShown(state, shown.summary);
            pushShown(state, shown.expanded);
            return 2;
        },
        .none => {
            const text = stringField(state, arena, 1, who ++ ": result", "text", true).?;
            c.lua_pushnil(state);
            pushShown(state, tools.content.text(arena, text) catch outOfMemory(state));
            return 2;
        },
    }
}

/// `jig.tools.<name>`: `{ name, description, prompt, parameters, actions, read_only, annotations }`
/// for the tool registered as `name`, made afresh, or nil.
fn describeTool(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    const host = Host.of(state);
    const found = if (lua.string(state, 2)) |name| host.registered(name) else null;
    const described = found orelse {
        c.lua_pushnil(state);
        return 1;
    };
    const parameters = jsonOrNull(state, host.jobArena(), described.parameters_json);
    c.lua_createtable(state, 0, 7);
    setString(state, "name", described.name);
    setString(state, "description", described.description);
    pushList(state, described.prompt);
    c.lua_setfield(state, -2, "prompt");
    c.lua_createtable(state, @intCast(described.actions.len), 0);
    for (described.actions, 1..) |action, index| {
        c.lua_createtable(state, 0, 2);
        setString(state, "name", action.name);
        setString(state, "label", action.label);
        c.lua_rawseti(state, -2, @intCast(index));
    }
    c.lua_setfield(state, -2, "actions");
    lua.pushJson(state, parameters);
    c.lua_setfield(state, -2, "parameters");
    c.lua_pushboolean(state, @intFromBool(described.isReadOnly()));
    c.lua_setfield(state, -2, "read_only");
    pushAnnotations(state, described.annotations);
    c.lua_setfield(state, -2, "annotations");
    return 1;
}

fn pushAnnotations(state: State, annotations: tools.Annotations) void {
    c.lua_createtable(state, 0, 5);
    if (annotations.title) |title| setString(state, "title", title);
    if (annotations.read_only) |v| setBool(state, "read_only", v);
    if (annotations.destructive) |v| setBool(state, "destructive", v);
    if (annotations.idempotent) |v| setBool(state, "idempotent", v);
    if (annotations.open_world) |v| setBool(state, "open_world", v);
}

fn setBool(state: State, key: [:0]const u8, value: bool) void {
    c.lua_pushboolean(state, @intFromBool(value));
    c.lua_setfield(state, -2, key);
}

/// Pushes text as a list of spans, or nil when it is empty.
fn pushShown(state: State, text: tools.content.Content) void {
    if (text.len == 0) return c.lua_pushnil(state);
    pushContent(state, text);
}

/// Pushes text as a list of spans.
fn pushContent(state: State, text: tools.content.Content) void {
    c.lua_createtable(state, @intCast(text.len), 0);
    for (text, 1..) |span, index| {
        pushSpan(state, span);
        c.lua_rawseti(state, -2, @intCast(index));
    }
}

/// Runs a `jig.sandbox.commands` function on `LuaActor` with `{ command, args, cwd, call? }`.
const SandboxRun = struct {
    host: *Host,
    arena: Allocator,
    function: u32,
    check: shims.Check,
    decision: sandbox.Decision = undefined,
    wait: ?u32 = null,
    /// Overlay ID being validated alongside rules; closed if `readRules` raises.
    pending_overlay: ?u32 = null,
    answered: Io.Event = .unset,
    overlay_rules: sandbox.Spec = .{},

    fn start(ctx: *anyopaque, state: State) ?u16 {
        const self: *SandboxRun = @ptrCast(@alignCast(ctx));
        _ = c.lua_rawgeti(state, c.LUA_REGISTRYINDEX, self.function);
        pushBase(state, self.host, .{}, 0);
        c.lua_createtable(state, 0, 4);
        setString(state, "command", self.check.command);
        c.lua_createtable(state, @intCast(self.check.args.len), 0);
        for (self.check.args, 1..) |arg, index| {
            lua.pushString(state, arg);
            c.lua_rawseti(state, -2, @intCast(index));
        }
        c.lua_setfield(state, -2, "args");
        setString(state, "cwd", self.check.cwd);
        if (self.check.call > 0) if (std.math.cast(c.lua_Integer, self.check.call)) |call_id| {
            c.lua_pushinteger(state, call_id);
            c.lua_setfield(state, -2, "call");
        };
        return 2;
    }

    fn finish(ctx: *anyopaque, state: State, results: c_int) void {
        const self: *SandboxRun = @ptrCast(@alignCast(ctx));
        keepFirst(state, results);
        const top = c.lua_gettop(state);
        const who = self.arena.print("jig.sandbox.commands.{s}()", .{self.check.command}) catch outOfMemory(state);
        if (overlayId(state, top)) |id| {
            self.awaitOverlayHandle(state, id, .{});
            return;
        }
        if (c.lua_type(state, top) == c.LUA_TTABLE) {
            _ = c.lua_rawgeti(state, top, 1);
            const first_overlay = overlayId(state, -1);
            c.lua_settop(state, -2);
            if (first_overlay) |id| {
                self.pending_overlay = id;
                const second = c.lua_rawgeti(state, top, 2);
                defer c.lua_settop(state, -2);
                const rules: sandbox.Spec = switch (second) {
                    c.LUA_TNIL => .{},
                    c.LUA_TTABLE => Host.readRules(state, self.arena, c.lua_gettop(state), who),
                    else => lua.raise(state, "{s}: an overlay takes a table of rules after it", .{who}),
                };
                self.pending_overlay = null;
                self.awaitOverlayHandle(state, id, rules);
                return;
            }
        }
        self.decision = Host.readDecision(state, self.arena, top, self.check.command, who, false);
    }

    fn awaitOverlayHandle(self: *SandboxRun, state: State, id: u32, rules: sandbox.Spec) void {
        if (self.host.registerWait(state, id, "sandbox.commands", &self.answered)) |reason| {
            self.decision = .{ .deny = reason };
        } else {
            self.wait = id;
            self.overlay_rules = rules;
        }
    }
};

fn overlayId(state: State, index: c_int) ?u32 {
    if (c.lua_type(state, index) != c.LUA_TTABLE) return null;
    if (c.lua_getmetatable(state, index) == 0) return null;
    _ = c.luaL_getmetatable(state, overlay_meta);
    const matches = c.lua_rawequal(state, -1, -2) != 0;
    c.lua_settop(state, -3);
    if (!matches) return null;
    return handleId(state, index);
}

const CallShow = struct {
    host: *const Host,
    function: c_int,
    /// The tool whose function it is.
    of: *const tools.Tool,
    ctx: tools.RenderContext,
    arena: Allocator,
    args: std.json.Value,
    /// Null when the call shows nothing.
    shown: ?tools.RenderedCall = null,

    fn body(vm: *lua.Vm, self: *CallShow) void {
        const state = vm.state;
        _ = c.lua_rawgeti(state, c.LUA_REGISTRYINDEX, self.function);
        pushBase(state, self.host, .{}, 1);
        if (self.ctx.cwd.len > 0) setString(state, "cwd", self.ctx.cwd);
        setTools(state, self.host, self.of, .render_call);
        lua.pushJson(state, self.args);
        c.lua_callk(state, 2, 2, 0, null);
        const who = "rendercall";
        const summary = returnedContent(state, self.arena, -2, who, .normal) orelse return;
        self.shown = .{ .summary = summary, .expanded = returnedContent(state, self.arena, -1, who, .normal) orelse &.{} };
    }
};

fn showCall(
    self: *const tools.Tool,
    ctx: tools.RenderContext,
    arena: Allocator,
    args_json: []const u8,
) Allocator.Error!?tools.RenderedCall {
    const renderer = switch (Renderer.ofCall(self)) {
        .lua => |renderer| renderer,
        .tool => |found| return found.render_call.?(found, ctx, arena, args_json),
        .none => return try rawCall(arena, args_json),
    };
    const host = luaTool(self).?.host;
    const args = std.json.parseFromSliceLeaky(std.json.Value, arena, args_json, .{}) catch {
        return try rawCall(arena, args_json);
    };
    var show: CallShow = .{ .host = host, .function = renderer.function, .of = renderer.of, .ctx = ctx, .arena = arena, .args = args };
    var work: Host.Job = undefined;
    work.init(host, .render, null);
    defer work.deinit();
    work.rendering = .{ .ctx = ctx };
    host.runBody(&work, CallShow, CallShow.body, &show) catch {
        // A render that no one waits for any more fails quietly.
        if (work.request.stopped != .interrupted) {
            host.tell(.err, renderFailure(arena, self.name, "rendercall", work.message()));
        }
        return try rawCall(arena, args_json);
    };
    return show.shown;
}

fn rawCall(arena: Allocator, args_json: []const u8) Allocator.Error!tools.RenderedCall {
    return .{ .summary = try tools.content.text(arena, args_json) };
}

const usage_fields = .{ "input", "output", "cache_read", "cache_write" };

/// A count that Lua code gave, at `index`. Raises when it is no count.
fn countAt(state: State, index: c_int, comptime who: []const u8) u64 {
    var is_number: c_int = 0;
    const number = c.lua_tonumberx(state, index, &is_number);
    if (is_number == 0 or !(number >= 0) or number > 1e18) lua.raise(state, who ++ " must be a count", .{});
    return @intFromFloat(number);
}

fn countField(state: State, index: c_int, comptime who: []const u8, comptime key: [:0]const u8) u64 {
    _ = c.lua_getfield(state, index, key);
    defer c.lua_settop(state, -2);
    return countAt(state, -1, who ++ "." ++ key);
}

/// Pushes what `jig.usage` returns.
fn pushUsage(state: State, status: widgets.Status) void {
    c.lua_createtable(state, 0, 7);
    inline for (usage_fields) |name| {
        c.lua_pushinteger(state, @intCast(@field(status.usage, name)));
        c.lua_setfield(state, -2, name);
    }
    c.lua_pushnumber(state, status.cost.usd);
    c.lua_setfield(state, -2, "cost");
    c.lua_pushinteger(state, status.cost.unpriced);
    c.lua_setfield(state, -2, "unpriced");
    c.lua_createtable(state, 0, @intCast(@min(status.models.len, std.math.maxInt(c_int))));
    for (status.models) |model| {
        c.luaL_checkstack(state, 4, "too many models");
        c.lua_createtable(state, 0, usage_fields.len + 1);
        inline for (usage_fields) |name| {
            c.lua_pushinteger(state, @intCast(@field(model.usage, name)));
            c.lua_setfield(state, -2, name);
        }
        if (model.cost) |cost| {
            c.lua_pushnumber(state, cost);
            c.lua_setfield(state, -2, "cost");
        }
        lua.pushString(state, model.name);
        c.lua_insert(state, -2);
        c.lua_settable(state, -3);
    }
    c.lua_setfield(state, -2, "models");
    if (widgets.cacheHit(status.usage)) |part| {
        c.lua_pushnumber(state, part);
        c.lua_setfield(state, -2, "cache_hit");
    }
    if (status.context) |context| {
        c.lua_createtable(state, 0, 2);
        c.lua_pushinteger(state, @intCast(context.tokens));
        c.lua_setfield(state, -2, "tokens");
        c.lua_pushinteger(state, @intCast(context.window));
        c.lua_setfield(state, -2, "window");
        c.lua_setfield(state, -2, "context");
    }
}

fn usage(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    const host = Host.of(state);
    var status: widgets.Status = .{ .model = "", .cwd = "" };
    if (host.reporter) |reporter| reporter.fill(reporter.ctx, host.jobArena(), &status) catch outOfMemory(state);
    pushUsage(state, status);
    return 1;
}

/// The status that the `ctx` of a widget function at `index` holds.
fn statusOf(state: State, arena: Allocator, comptime who: []const u8) widgets.Status {
    c.luaL_checktype(state, 1, c.LUA_TTABLE);
    var status: widgets.Status = .{
        .model = stringField(state, arena, 1, who, "model", true).?,
        .cwd = stringField(state, arena, 1, who, "cwd", true).?,
        .home = stringField(state, arena, 1, who, "home", false),
    };
    if (stringField(state, arena, 1, who, "thinking", false)) |name| {
        status.level = std.meta.stringToEnum(models.Level, name) orelse lua.raise(state, who ++ ".thinking: unknown level {s}", .{name});
    }
    switch (c.lua_getfield(state, 1, "activity")) {
        c.LUA_TNIL => {},
        c.LUA_TTABLE => {
            status.activity = .{ .text = stringField(state, arena, -1, who ++ ".activity", "text", true).? };
            if (c.lua_getfield(state, -1, "progress") != c.LUA_TNIL) {
                status.activity.?.progress = @intCast(@min(100, countAt(state, -1, who ++ ".activity.progress")));
            }
            c.lua_settop(state, -2);
        },
        else => lua.raise(state, who ++ ".activity must be a table", .{}),
    }
    c.lua_settop(state, -2);
    switch (c.lua_getfield(state, 1, "usage")) {
        c.LUA_TNIL => {},
        c.LUA_TTABLE => {
            inline for (usage_fields) |name| @field(status.usage, name) = countField(state, -1, who ++ ".usage", name);
            status.cost = .{};
            if (c.lua_getfield(state, -1, "cost") != c.LUA_TNIL) {
                var is_number: c_int = 0;
                status.cost.usd = c.lua_tonumberx(state, -1, &is_number);
                if (is_number == 0) lua.raise(state, who ++ ".usage.cost must be a number", .{});
            }
            c.lua_settop(state, -2);
            if (c.lua_getfield(state, -1, "unpriced") != c.LUA_TNIL) {
                status.cost.unpriced = @intCast(@min(std.math.maxInt(u32), countAt(state, -1, who ++ ".usage.unpriced")));
            }
            c.lua_settop(state, -2);
            switch (c.lua_getfield(state, -1, "context")) {
                c.LUA_TNIL => {},
                c.LUA_TTABLE => {
                    const window = countField(state, -1, who ++ ".usage.context", "window");
                    if (window == 0) lua.raise(state, who ++ ".usage.context.window must not be zero", .{});
                    status.context = .{ .tokens = countField(state, -1, who ++ ".usage.context", "tokens"), .window = window };
                },
                else => lua.raise(state, who ++ ".usage.context must be a table", .{}),
            }
            c.lua_settop(state, -2);
        },
        else => lua.raise(state, who ++ ".usage must be a table", .{}),
    }
    c.lua_settop(state, -2);
    switch (c.lua_getfield(state, 1, "actions")) {
        c.LUA_TNIL => {},
        c.LUA_TTABLE => {
            const hints = arena.alloc(widgets.Hint, c.lua_rawlen(state, -1)) catch outOfMemory(state);
            for (hints, 1..) |*hint, index| {
                if (c.lua_rawgeti(state, -1, @intCast(index)) != c.LUA_TTABLE) lua.raise(state, who ++ ".actions must be a list of tables", .{});
                hint.* = .{
                    .name = stringField(state, arena, -1, who ++ ".actions", "name", true).?,
                    .label = stringField(state, arena, -1, who ++ ".actions", "label", true).?,
                    .key = stringField(state, arena, -1, who ++ ".actions", "key", false),
                };
                c.lua_settop(state, -2);
            }
            status.actions = hints;
        },
        else => lua.raise(state, who ++ ".actions must be a list", .{}),
    }
    c.lua_settop(state, -2);
    return status;
}

/// Pushes the `ctx` that the functions of `jig.ui` get.
fn pushContext(state: State, status: widgets.Status) void {
    c.lua_createtable(state, 0, 8);
    pushNow(state, status.now_ms);
    setString(state, "model", status.model);
    if (status.level) |level| setString(state, "thinking", @tagName(level));
    setString(state, "cwd", status.cwd);
    if (status.home) |home| setString(state, "home", home);
    if (status.activity) |activity| {
        c.lua_createtable(state, 0, 2);
        setString(state, "text", activity.text);
        if (activity.progress) |percent| {
            c.lua_pushinteger(state, percent);
            c.lua_setfield(state, -2, "progress");
        }
        c.lua_setfield(state, -2, "activity");
    }
    pushUsage(state, status);
    c.lua_setfield(state, -2, "usage");
    pushHints(state, status.actions);
    c.lua_setfield(state, -2, "actions");
}

/// Pushes a row as Lua code writes it, each segment a list of spans, so that
/// Lua code can add to any segment.
fn pushRow(state: State, row: widgets.Row) void {
    c.lua_createtable(state, @intCast(row.len), 0);
    for (row, 1..) |segment, number| {
        c.lua_createtable(state, @intCast(segment.len), 0);
        for (segment, 1..) |span, index| {
            pushSpan(state, span);
            c.lua_rawseti(state, -2, @intCast(index));
        }
        _ = c.luaL_getmetatable(state, segment_meta);
        _ = c.lua_setmetatable(state, -2);
        c.lua_rawseti(state, -2, @intCast(number));
    }
}

/// `jig.ui.footer` until `init.lua` sets another: the footer of jig.
fn uiFooter(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    const arena = Host.of(state).jobArena();
    const rows = widgets.defaultFooter(arena, statusOf(state, arena, "jig.ui.footer: ctx")) catch outOfMemory(state);
    c.lua_createtable(state, @intCast(rows.len), 0);
    for (rows, 1..) |row, number| {
        pushRow(state, row);
        c.lua_rawseti(state, -2, @intCast(number));
    }
    return 1;
}

/// `jig.ui.editor` until `init.lua` sets another: the borders of the editor of jig.
fn uiEditor(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    const arena = Host.of(state).jobArena();
    const borders = widgets.defaultEditor(arena, statusOf(state, arena, "jig.ui.editor: ctx")) catch outOfMemory(state);
    c.lua_createtable(state, 0, 2);
    pushRow(state, borders[0]);
    c.lua_setfield(state, -2, "top");
    pushRow(state, borders[1]);
    c.lua_setfield(state, -2, "bottom");
    return 1;
}

fn uiSpinner(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    const default = tools.content.default_spinner;
    if (c.lua_type(state, 1) <= c.LUA_TNIL) {
        pushSpan(state, default);
        return 1;
    }
    c.luaL_checktype(state, 1, c.LUA_TTABLE);
    var spin = default.style.spinner.?;
    if (c.lua_getfield(state, 1, "interval") != c.LUA_TNIL) spin.interval_ms = spinnerInterval(state, -1, "jig.ui.spinner");
    c.lua_settop(state, -2);
    switch (c.lua_getfield(state, 1, "frames")) {
        c.LUA_TNIL => lua.pushString(state, default.text),
        c.LUA_TTABLE => {
            const list = c.lua_gettop(state);
            const count: c_int = @intCast(c.lua_rawlen(state, list));
            if (count == 0) lua.raise(state, "jig.ui.spinner: frames must have one at least", .{});
            c.luaL_checkstack(state, 2 * count, "jig.ui.spinner");
            var index: c_int = 1;
            while (index <= count) : (index += 1) {
                if (index > 1) lua.pushString(state, "\n");
                if (c.lua_rawgeti(state, list, index) != c.LUA_TSTRING) lua.raise(state, "jig.ui.spinner: frame {d} must be a string", .{index});
                if (std.mem.findScalar(u8, lua.string(state, -1).?, '\n') != null) lua.raise(state, "jig.ui.spinner: frame {d} has a newline", .{index});
            }
            c.lua_concat(state, 2 * count - 1);
        },
        else => lua.raise(state, "jig.ui.spinner: frames must be a list of strings", .{}),
    }
    pushSpan(state, .{ .text = lua.string(state, -1).?, .style = .{ .spinner = spin } });
    return 1;
}

/// How often a spinner turns, from a number of seconds at `index`.
fn spinnerInterval(state: State, index: c_int, who: []const u8) u16 {
    if (c.lua_type(state, index) != c.LUA_TNUMBER) lua.raise(state, "{s}: the interval of a spinner must be a number", .{who});
    const seconds = c.lua_tonumberx(state, index, null);
    if (!(seconds >= 0.05 and seconds <= 60)) lua.raise(state, "{s}: the interval of a spinner must be from 0.05 to 60 seconds", .{who});
    return @intFromFloat(@round(seconds * std.time.ms_per_s));
}

/// `..` of a span or a segment: a segment with the spans of both sides.
fn concat(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    c.lua_createtable(state, 4, 0);
    const out = c.lua_gettop(state);
    var count: c_int = 0;
    for ([_]c_int{ 1, 2 }) |side| {
        if (isSpan(state, side)) {
            c.lua_pushvalue(state, side);
            count += 1;
            c.lua_rawseti(state, out, count);
            continue;
        }
        if (c.lua_type(state, side) != c.LUA_TTABLE) {
            lua.raise(state, "cannot join a {s} with a span", .{std.mem.span(c.luaL_typename(state, side))});
        }
        const len: c_int = @intCast(c.lua_rawlen(state, side));
        var index: c_int = 1;
        while (index <= len) : (index += 1) {
            _ = c.lua_rawgeti(state, side, index);
            count += 1;
            c.lua_rawseti(state, out, count);
        }
    }
    _ = c.luaL_getmetatable(state, segment_meta);
    _ = c.lua_setmetatable(state, out);
    return 1;
}

/// Whether the value at `index` is one span rather than a segment: a
/// string, or `{ text, attrs }`.
fn isSpan(state: State, index: c_int) bool {
    switch (c.lua_type(state, index)) {
        c.LUA_TSTRING, c.LUA_TNUMBER => return true,
        c.LUA_TTABLE => {},
        else => return false,
    }
    if (c.lua_getmetatable(state, index) != 0) {
        _ = c.luaL_getmetatable(state, span_meta);
        const span = c.lua_rawequal(state, -1, -2) != 0;
        c.lua_settop(state, -3);
        if (span) return true;
    }
    defer c.lua_settop(state, -3);
    if (c.lua_rawgeti(state, index, 1) != c.LUA_TSTRING) {
        _ = c.lua_rawgeti(state, index, 2);
        return false;
    }
    return switch (c.lua_rawgeti(state, index, 2)) {
        c.LUA_TNIL => true,
        // Attributes, and not a second span.
        c.LUA_TTABLE => attrs: {
            const first = c.lua_rawgeti(state, -1, 1);
            c.lua_settop(state, -2);
            break :attrs first == c.LUA_TNIL;
        },
        else => false,
    };
}

/// Pushes a span as Lua code writes it: a string, or `{ text, attrs }`.
fn pushSpan(state: State, span: tools.content.Span) void {
    if (std.meta.eql(span.style, tools.content.Style{})) {
        return lua.pushString(state, span.text);
    }
    c.lua_createtable(state, 2, 0);
    lua.pushString(state, span.text);
    c.lua_rawseti(state, -2, 1);
    c.lua_createtable(state, 0, 3);
    if (span.style.role != .normal) setString(state, "role", span.style.role.name());
    inline for (.{ "bold", "italic", "gutter" }) |name| if (@field(span.style, name)) {
        c.lua_pushboolean(state, 1);
        c.lua_setfield(state, -2, name);
    };
    if (span.style.spinner) |spin| {
        c.lua_pushnumber(state, @as(f64, @floatFromInt(spin.interval_ms)) / std.time.ms_per_s);
        c.lua_setfield(state, -2, "spinner");
    }
    c.lua_rawseti(state, -2, 2);
    _ = c.luaL_getmetatable(state, span_meta);
    _ = c.lua_setmetatable(state, -2);
}

const BoundRun = struct {
    host: *const Host,
    function: i32,
    args_json: []const u8,
    arena: Allocator,

    fn start(ctx: *anyopaque, state: State) ?u16 {
        const self: *BoundRun = @ptrCast(@alignCast(ctx));
        _ = c.lua_rawgeti(state, c.LUA_REGISTRYINDEX, self.function);
        pushBase(state, self.host, .{}, 0);
        if (self.args_json.len == 0) {
            c.lua_pushnil(state);
        } else {
            const args = std.json.parseFromSliceLeaky(
                std.json.Value,
                self.arena,
                self.args_json,
                .{},
            ) catch outOfMemory(state);
            lua.pushJson(state, args);
        }
        return 2;
    }

    fn finish(_: *anyopaque, _: State, _: c_int) void {}
};

fn bind(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    const host = Host.of(state);
    const bindings = host.bindings orelse lua.raise(state, "jig.bind: keys cannot be bound here", .{});
    var len: usize = 0;
    const text = c.luaL_checklstring(state, 1, &len)[0..len];
    const key = keys.parse(text) catch lua.raise(state, "jig.bind: cannot read the key {s}", .{text});
    const args_json = switch (c.lua_type(state, 3)) {
        c.LUA_TNONE, c.LUA_TNIL => "",
        c.LUA_TTABLE => encode(state, host.jobArena(), 3, "jig.bind: args"),
        else => lua.raise(state, "jig.bind: args must be a table", .{}),
    };
    const action: actions.Action = switch (c.lua_type(state, 2)) {
        c.LUA_TSTRING => .{ .name = lua.string(state, 2).? },
        c.LUA_TFUNCTION => function: {
            c.lua_pushvalue(state, 2);
            break :function .{ .function = c.luaL_ref(state, c.LUA_REGISTRYINDEX) };
        },
        else => lua.raise(state, "jig.bind: the action must be the name of an action or a function", .{}),
    };
    bindings.bind(key, action, args_json) catch outOfMemory(state);
    return 0;
}

fn unbind(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    const host = Host.of(state);
    const bindings = host.bindings orelse lua.raise(state, "jig.unbind: keys cannot be bound here", .{});
    var len: usize = 0;
    const text = c.luaL_checklstring(state, 1, &len)[0..len];
    const key = keys.parse(text) catch lua.raise(state, "jig.unbind: cannot read the key {s}", .{text});
    const name: ?[]const u8 = switch (c.lua_type(state, 2)) {
        c.LUA_TNONE, c.LUA_TNIL => null,
        c.LUA_TSTRING => lua.string(state, 2).?,
        else => lua.raise(state, "jig.unbind: the action must be the name of an action", .{}),
    };
    _ = bindings.unbind(key, name) catch outOfMemory(state);
    return 0;
}

fn bindingList(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    const host = Host.of(state);
    const arena = host.jobArena();
    const all = if (host.bindings) |bindings| bindings.snapshot(arena) catch outOfMemory(state) else &.{};
    c.lua_createtable(state, @intCast(all.len), 0);
    for (all, 1..) |binding, index| {
        c.lua_createtable(state, 0, 3);
        setString(state, "key", actions.spell(arena, binding.key) catch outOfMemory(state));
        switch (binding.action) {
            .name => |name| lua.pushString(state, name),
            .function => |function| _ = c.lua_rawgeti(state, c.LUA_REGISTRYINDEX, function),
        }
        c.lua_setfield(state, -2, "action");
        if (binding.args_json.len > 0) {
            const args = std.json.parseFromSliceLeaky(std.json.Value, arena, binding.args_json, .{}) catch outOfMemory(state);
            lua.pushJson(state, args);
            c.lua_setfield(state, -2, "args");
        }
        c.lua_rawseti(state, -2, @intCast(index));
    }
    return 1;
}

/// Pushes a list of the actions that can run now, as the footer gets them.
fn pushHints(state: State, hints: []const widgets.Hint) void {
    c.lua_createtable(state, @intCast(hints.len), 0);
    for (hints, 1..) |hint, index| {
        pushHint(state, hint);
        c.lua_rawseti(state, -2, @intCast(index));
    }
}

fn pushHint(state: State, hint: widgets.Hint) void {
    c.lua_createtable(state, 0, 4);
    setString(state, "name", hint.name);
    setString(state, "label", hint.label);
    if (hint.key) |key| setString(state, "key", key);
}

/// Pushes `jig.actions`: each action that can run now, at its name, with
/// `trigger`.
fn pushActions(state: State, host: *Host) void {
    const arena = host.jobArena();
    const hints = if (host.actor) |actor| actor.list(actor.ctx, arena) catch outOfMemory(state) else &.{};
    c.lua_createtable(state, 0, @intCast(hints.len));
    for (hints) |hint| {
        const top = c.lua_gettop(state);
        var parts = std.mem.splitScalar(u8, hint.name, '.');
        var part = parts.next().?;
        while (parts.peek()) |_| : (part = parts.next().?) {
            lua.pushString(state, part);
            if (c.lua_rawget(state, -2) != c.LUA_TTABLE) {
                c.lua_settop(state, -2);
                c.lua_createtable(state, 0, 2);
                lua.pushString(state, part);
                c.lua_pushvalue(state, -2);
                c.lua_rawset(state, -4);
            }
        }
        lua.pushString(state, part);
        pushHint(state, hint);
        c.lua_pushlightuserdata(state, host);
        lua.pushString(state, hint.name);
        c.lua_pushcclosure(state, triggerAction, 2);
        c.lua_setfield(state, -2, "trigger");
        c.lua_rawset(state, -3);
        c.lua_settop(state, top);
    }
}

fn triggerAction(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    const host = Host.of(state);
    const name = lua.string(state, c.lua_upvalueindex(2)).?;
    const ran = if (host.actor) |actor| actor.trigger(actor.ctx, name) else false;
    c.lua_pushboolean(state, @intFromBool(ran));
    return 1;
}

fn widgetOf(comptime kind: [:0]const u8) lua.Function {
    return struct {
        fn make(state_or_null: ?State) callconv(.c) c_int {
            const state = state_or_null.?;
            c.luaL_checktype(state, 1, c.LUA_TTABLE);
            c.lua_createtable(state, 0, 4);
            c.lua_pushnil(state);
            while (c.lua_next(state, 1) != 0) {
                c.lua_pushvalue(state, -2);
                c.lua_rotate(state, -2, 1);
                c.lua_rawset(state, -4);
            }
            lua.pushString(state, kind);
            c.lua_setfield(state, -2, "kind");
            return 1;
        }
    }.make;
}

const kinds = @typeInfo(overlays.Kind).@"enum".field_names;

/// Reads the widget tree at `index` into nodes in preorder.
const TreeReader = struct {
    arena: Allocator,
    who: []const u8,
    nodes: std.ArrayList(overlays.Node) = .empty,

    fn read(self: *TreeReader, state: State, index: c_int) void {
        const at = c.lua_absindex(state, index);
        const position = self.nodes.items.len;
        self.nodes.append(self.arena, .{ .kind = .text }) catch outOfMemory(state);
        const kind_name: []const u8 = if (c.lua_type(state, at) == c.LUA_TTABLE) kind: {
            const kind_type = c.lua_getfield(state, at, "kind");
            defer c.lua_settop(state, -2);
            if (kind_type == c.LUA_TNIL) break :kind "text";
            if (kind_type != c.LUA_TSTRING) lua.raise(state, "{s}: kind must be a string", .{self.who});
            break :kind self.arena.dupe(u8, lua.string(state, -1).?) catch outOfMemory(state);
        } else "text";
        const kind = std.meta.stringToEnum(overlays.Kind, kind_name) orelse
            lua.raise(state, "{s}: unknown kind of widget {s}", .{ self.who, kind_name });
        var node: overlays.Node = .{ .kind = kind };
        switch (kind) {
            .text => node.text = tools.content.Block.init(self.arena, self.segment(state, at)) catch outOfMemory(state),
            .list => {
                if (c.lua_getfield(state, at, "items") != c.LUA_TTABLE) lua.raise(state, "{s}: a list needs items", .{self.who});
                const items = self.arena.alloc(overlays.Item, c.lua_rawlen(state, -1)) catch outOfMemory(state);
                for (items, 1..) |*item, number| {
                    switch (c.lua_rawgeti(state, -1, @intCast(number))) {
                        c.LUA_TSTRING, c.LUA_TNUMBER => item.* = .{ .label = self.text(state, -1) },
                        c.LUA_TTABLE => item.* = .{
                            .label = textField(state, self.arena, -1, "jig.ui: an item", "label", true).?,
                            .detail = textField(state, self.arena, -1, "jig.ui: an item", "detail", false) orelse "",
                        },
                        else => lua.raise(state, "{s}: item {d} must be a string or a table with label", .{ self.who, number }),
                    }
                    c.lua_settop(state, -2);
                }
                c.lua_settop(state, -2);
                node.items = items;
                _ = c.lua_getfield(state, at, "filter");
                node.filter = c.lua_toboolean(state, -1) != 0;
                c.lua_settop(state, -2);
                if (c.lua_getfield(state, at, "selected") != c.LUA_TNIL) {
                    const selected = c.lua_tointegerx(state, -1, null);
                    node.selected = @intCast(std.math.clamp(selected - 1, 0, @max(@as(i64, @intCast(items.len)) - 1, 0)));
                }
                c.lua_settop(state, -2);
            },
            .field => {
                node.value = textField(state, self.arena, at, "jig.ui: a field", "value", false) orelse "";
                node.placeholder = textField(state, self.arena, at, "jig.ui: a field", "placeholder", false) orelse "";
            },
            .box, .column, .row => {
                if (kind == .box) node.title = textField(state, self.arena, at, "jig.ui: a box", "title", false) orelse "";
                const count = c.lua_rawlen(state, at);
                if (kind == .box and count != 1) lua.raise(state, "{s}: a box holds one widget", .{self.who});
                node.children = @intCast(count);
                for (1..count + 1) |number| {
                    _ = c.lua_rawgeti(state, at, @intCast(number));
                    self.read(state, -1);
                    c.lua_settop(state, -2);
                }
            },
        }
        self.nodes.items[position] = node;
    }

    fn text(self: *TreeReader, state: State, index: c_int) []const u8 {
        return self.arena.print("{f}", .{std.unicode.fmtUtf8(lua.string(state, index).?)}) catch outOfMemory(state);
    }

    /// A string, a span or a list of spans.
    fn segment(self: *TreeReader, state: State, at: c_int) tools.content.Content {
        if (isSpan(state, at)) return self.arena.dupe(tools.content.Span, &.{self.span(state, at)}) catch outOfMemory(state);
        if (c.lua_type(state, at) != c.LUA_TTABLE) lua.raise(state, "{s}: a text must be a string, a span or a list of spans", .{self.who});
        const spans = self.arena.alloc(tools.content.Span, c.lua_rawlen(state, at)) catch outOfMemory(state);
        for (spans, 1..) |*piece, number| {
            _ = c.lua_rawgeti(state, at, @intCast(number));
            piece.* = self.span(state, -1);
            c.lua_settop(state, -2);
        }
        return spans;
    }

    fn span(self: *TreeReader, state: State, index: c_int) tools.content.Span {
        const at = c.lua_absindex(state, index);
        switch (c.lua_type(state, at)) {
            c.LUA_TSTRING, c.LUA_TNUMBER => return .{ .text = self.text(state, at) },
            c.LUA_TTABLE => {},
            else => lua.raise(state, "{s}: a text must be a string, a span or a list of spans", .{self.who}),
        }
        if (c.lua_rawgeti(state, at, 1) != c.LUA_TSTRING) lua.raise(state, "{s}: a span has no text", .{self.who});
        var result: tools.content.Span = .{ .text = self.text(state, -1) };
        c.lua_settop(state, -2);
        if (c.lua_rawgeti(state, at, 2) == c.LUA_TTABLE) {
            var run: WidgetRun = .{ .arena = self.arena, .status = .{ .model = "", .cwd = "" }, .kind = .footer };
            result.style = run.readAttrs(state, "a text", 1);
        }
        c.lua_settop(state, -2);
        return result;
    }
};

/// Pushes the widget at preorder `target` of the tree at `index`, or nothing
/// when there is none. Returns the next preorder index.
fn pushWidgetAt(state: State, index: c_int, start: u32, target: u32, found: *bool) u32 {
    const at = c.lua_absindex(state, index);
    if (start == target) {
        c.lua_pushvalue(state, at);
        found.* = true;
        return start + 1;
    }
    var next = start + 1;
    if (c.lua_type(state, at) != c.LUA_TTABLE) return next;
    if (c.lua_getfield(state, at, "kind") != c.LUA_TSTRING) {
        c.lua_settop(state, -2);
        return next;
    }
    const kind = std.meta.stringToEnum(overlays.Kind, lua.string(state, -1).?) orelse .text;
    c.lua_settop(state, -2);
    if (kind != .box and kind != .column and kind != .row) return next;
    const count = c.lua_rawlen(state, at);
    for (1..count + 1) |number| {
        _ = c.lua_rawgeti(state, at, @intCast(number));
        next = pushWidgetAt(state, -1, next, target, found);
        if (found.*) {
            c.lua_rotate(state, -2, 1);
            c.lua_settop(state, -2);
            return next;
        }
        c.lua_settop(state, -2);
    }
    return next;
}

fn readOverlay(state: State, arena: Allocator, tree: c_int, options: c_int, who: []const u8) overlays.Overlay {
    var reader: TreeReader = .{ .arena = arena, .who = who };
    reader.read(state, tree);
    var overlay: overlays.Overlay = .{ .id = 0, .nodes = reader.nodes.items };
    if (c.lua_type(state, options) != c.LUA_TTABLE) return overlay;
    if (stringField(state, arena, options, "jig.ui.open: opts", "place", false)) |name| {
        overlay.place = std.meta.stringToEnum(overlays.Place, name) orelse lua.raise(state, "{s}: unknown place {s}", .{ who, name });
    }
    inline for (.{ "width", "height" }) |name| {
        switch (c.lua_getfield(state, options, name)) {
            c.LUA_TNIL => {},
            c.LUA_TNUMBER => @field(overlay, name) = .{ .cells = @intCast(std.math.clamp(c.lua_tointegerx(state, -1, null), 1, std.math.maxInt(u16))) },
            c.LUA_TSTRING => {
                const text = lua.string(state, -1).?;
                const number = if (std.mem.endsWith(u8, text, "%")) std.fmt.parseInt(u8, text[0 .. text.len - 1], 10) catch null else null;
                @field(overlay, name) = .{ .percent = number orelse lua.raise(state, "{s}: " ++ name ++ " must be a number of cells or a percent such as \"60%\"", .{who}) };
            },
            else => lua.raise(state, "{s}: " ++ name ++ " must be a number of cells or a percent such as \"60%\"", .{who}),
        }
        c.lua_settop(state, -2);
    }
    return overlay;
}

fn uiOpen(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    const host = Host.of(state);
    const arena = host.jobArena();
    c.luaL_checkany(state, 1);
    const has_options = c.lua_type(state, 2) == c.LUA_TTABLE;
    if (!has_options and c.lua_type(state, 2) > c.LUA_TNIL) lua.raise(state, "jig.ui.open: opts must be a table", .{});
    const overlay = readOverlay(state, arena, 1, 2, "jig.ui.open");
    if (has_options) {
        const kind = c.lua_getfield(state, 2, "on");
        if (kind != c.LUA_TNIL and kind != c.LUA_TFUNCTION) lua.raise(state, "jig.ui.open: on must be a function", .{});
        c.lua_settop(state, -2);
    }
    const id: u32 = if (host.overlayer) |overlayer|
        overlayer.open(overlayer.ctx, overlay, host.overlayHandler()) catch outOfMemory(state)
    else
        0;

    // The handle.
    c.lua_createtable(state, 0, 1);
    c.lua_pushinteger(state, id);
    c.lua_setfield(state, -2, "id");
    _ = c.luaL_getmetatable(state, overlay_meta);
    _ = c.lua_setmetatable(state, -2);
    const handle = c.lua_gettop(state);

    if (id == 0) {
        // No UI before the core runs, so it is cancelled at once.
        if (has_options and c.lua_getfield(state, 2, "on") == c.LUA_TFUNCTION) {
            pushBase(state, Host.of(state), .{}, 0);
            pushEvent(state, .{ .id = 0, .kind = .cancel }, handle, null);
            c.lua_callk(state, 2, 0, 0, null);
        } else if (has_options) c.lua_settop(state, -2);
        c.lua_settop(state, handle);
        return 1;
    }
    _ = c.lua_rawgeti(state, c.LUA_REGISTRYINDEX, host.open_overlays);
    c.lua_createtable(state, 0, 3);
    c.lua_pushvalue(state, 1);
    c.lua_setfield(state, -2, "tree");
    if (has_options) {
        _ = c.lua_getfield(state, 2, "on");
        c.lua_setfield(state, -2, "on");
    }
    c.lua_pushvalue(state, handle);
    c.lua_setfield(state, -2, "handle");
    c.lua_rawseti(state, -2, id);
    c.lua_settop(state, handle);
    return 1;
}

/// The id of the handle at `index`.
fn handleId(state: State, index: c_int) u32 {
    if (c.lua_type(state, index) != c.LUA_TTABLE or c.lua_getfield(state, index, "id") != c.LUA_TNUMBER) {
        lua.raise(state, "the handle of an overlay is needed, as in overlay:close()", .{});
    }
    defer c.lua_settop(state, -2);
    return @intCast(c.lua_tointegerx(state, -1, null));
}

fn overlayUpdate(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    const host = Host.of(state);
    const id = handleId(state, 1);
    const overlay = readOverlay(state, host.jobArena(), 2, 3, "overlay:update");
    _ = c.lua_rawgeti(state, c.LUA_REGISTRYINDEX, host.open_overlays);
    if (c.lua_rawgeti(state, -1, id) != c.LUA_TTABLE) return 0;
    c.lua_pushvalue(state, 2);
    c.lua_setfield(state, -2, "tree");
    if (host.overlayer) |overlayer| overlayer.update(overlayer.ctx, id, overlay) catch outOfMemory(state);
    return 0;
}

fn overlayClose(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    const host = Host.of(state);
    const id = handleId(state, 1);
    _ = c.lua_rawgeti(state, c.LUA_REGISTRYINDEX, host.open_overlays);
    if (c.lua_rawgeti(state, -1, id) != c.LUA_TTABLE) return 0;
    if (host.overlayer) |overlayer| overlayer.close(overlayer.ctx, id);
    const delivering = if (host.job()) |work| work.delivering else null;
    if (delivering == id) {
        // Its `on` runs, and the answer is what it returns.
        c.lua_pushboolean(state, 1);
        c.lua_setfield(state, -2, "closed");
    } else {
        host.finishOverlay(state, id, null, false);
    }
    return 0;
}

/// Pushes the table that `on` gets. `entry` is the index of the entry of
/// the overlay, for its tree, or null.
fn pushEvent(state: State, event: overlays.Event, handle: c_int, entry: ?c_int) void {
    c.lua_createtable(state, 0, 4);
    setString(state, "kind", @tagName(event.kind));
    c.lua_pushvalue(state, handle);
    c.lua_setfield(state, -2, "overlay");
    if (event.kind != .submit) return;
    const tree = entry orelse return;
    _ = c.lua_getfield(state, tree, "tree");
    var found = false;
    _ = pushWidgetAt(state, -1, 0, event.widget, &found);
    if (!found) {
        c.lua_settop(state, -2);
        return;
    }
    // The widget, and what it submitted: the text of a field, or the value of an item.
    c.lua_pushvalue(state, -1);
    c.lua_setfield(state, -4, "widget");
    if (event.index) |index| {
        if (c.lua_getfield(state, -1, "items") == c.LUA_TTABLE) {
            switch (c.lua_rawgeti(state, -1, @intCast(index + 1))) {
                c.LUA_TTABLE => {
                    if (c.lua_getfield(state, -1, "value") == c.LUA_TNIL) {
                        c.lua_settop(state, -2);
                        _ = c.lua_getfield(state, -1, "label");
                    }
                    c.lua_rotate(state, -2, 1);
                    c.lua_settop(state, -2);
                },
                else => {},
            }
            c.lua_setfield(state, -5, "value");
        }
        c.lua_settop(state, -2);
    } else {
        lua.pushString(state, event.text);
        c.lua_setfield(state, -4, "value");
    }
    c.lua_settop(state, -3);
}

const DeliverRun = struct {
    host: *Host,
    event: overlays.Event,
    entry: ?c_int = null,

    fn start(ctx: *anyopaque, state: State) ?u16 {
        const self: *DeliverRun = @ptrCast(@alignCast(ctx));
        _ = c.lua_rawgeti(state, c.LUA_REGISTRYINDEX, self.host.open_overlays);
        if (c.lua_rawgeti(state, -1, self.event.id) != c.LUA_TTABLE) return null;
        const entry = c.lua_gettop(state);
        self.entry = entry;
        _ = c.lua_getfield(state, entry, "handle");
        const handle = c.lua_gettop(state);
        if (c.lua_getfield(state, entry, "on") != c.LUA_TFUNCTION) {
            c.lua_settop(state, handle);
            return null;
        }
        pushBase(state, self.host, .{}, 0);
        pushEvent(state, self.event, handle, entry);
        return 2;
    }

    fn finish(ctx: *anyopaque, state: State, results: c_int) void {
        const self: *DeliverRun = @ptrCast(@alignCast(ctx));
        const entry = self.entry orelse return;
        keepFirst(state, results);
        const reason: ?[]const u8 = if (c.lua_type(state, -1) == c.LUA_TSTRING) lua.string(state, -1).? else null;
        _ = c.lua_getfield(state, entry, "closed");
        const closed = c.lua_toboolean(state, -1) != 0;
        c.lua_settop(state, -2);
        if (self.event.kind == .cancel) {
            self.host.finishOverlay(state, self.event.id, reason, false);
        } else if (closed) {
            self.host.finishOverlay(state, self.event.id, reason, true);
        }
    }
};

/// The functions of the dialogs, which call `fn` of the user with the answer.
const Dialog = enum { select, confirm, ask };

fn dialogOn(comptime dialog: Dialog) lua.Function {
    return struct {
        fn on(state_or_null: ?State) callconv(.c) c_int {
            const state = state_or_null.?;
            _ = c.lua_getfield(state, 2, "kind");
            const submitted = std.mem.eql(u8, lua.string(state, -1) orelse "", "submit");
            c.lua_settop(state, -2);
            if (submitted) {
                _ = c.lua_getfield(state, 2, "overlay");
                _ = c.lua_getfield(state, -1, "close");
                c.lua_rotate(state, -2, 1);
                c.lua_callk(state, 1, 0, 0, null);
            }
            c.lua_pushvalue(state, c.lua_upvalueindex(2));
            if (c.lua_type(state, -1) != c.LUA_TFUNCTION) {
                if (dialog != .confirm or !submitted) return 0;
                _ = c.lua_getfield(state, 2, "value");
                if (std.mem.eql(u8, lua.string(state, -1) orelse "", "Yes")) return 0;
                lua.pushString(state, "the user said no");
                return 1;
            }
            c.lua_pushvalue(state, 1);
            switch (dialog) {
                .select, .ask => if (submitted) {
                    _ = c.lua_getfield(state, 2, "value");
                } else c.lua_pushnil(state),
                .confirm => {
                    _ = c.lua_getfield(state, 2, "value");
                    const yes = submitted and std.mem.eql(u8, lua.string(state, -1) orelse "", "Yes");
                    c.lua_settop(state, -2);
                    c.lua_pushboolean(state, @intFromBool(yes));
                },
            }
            c.lua_callk(state, 2, 1, 0, returnOne);
            return 1;
        }

        fn returnOne(_: ?State, _: c_int, _: c.lua_KContext) callconv(.c) c_int {
            return 1;
        }
    }.on;
}

/// Opens the tree on top of the stack as dialog `dialog` with the function at `function`.
fn openDialog(state: State, comptime dialog: Dialog, function: c_int) c_int {
    const tree = c.lua_gettop(state);
    if (c.lua_type(state, function) != c.LUA_TFUNCTION and c.lua_type(state, function) > c.LUA_TNIL) {
        lua.raise(state, "jig.ui." ++ @tagName(dialog) ++ ": the last argument must be a function", .{});
    }
    _ = c.lua_getglobal(state, "jig");
    _ = c.lua_getfield(state, -1, "ui");
    _ = c.lua_getfield(state, -1, "open");
    c.lua_pushvalue(state, tree);
    c.lua_createtable(state, 0, 1);
    c.lua_pushlightuserdata(state, Host.of(state));
    c.lua_pushvalue(state, function);
    c.lua_pushcclosure(state, dialogOn(dialog), 2);
    c.lua_setfield(state, -2, "on");
    c.lua_callk(state, 2, 1, 0, null);
    return 1;
}

fn pushWidget(state: State, comptime kind: []const u8) void {
    lua.pushString(state, kind);
    c.lua_setfield(state, -2, "kind");
}

fn uiSelect(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    c.luaL_checktype(state, 1, c.LUA_TTABLE);
    const opts: c_int = if (c.lua_type(state, 2) == c.LUA_TTABLE) 2 else 0;
    const function: c_int = if (opts != 0 or c.lua_isnoneornil(state, 2)) 3 else 2;
    c.lua_settop(state, 3);
    c.lua_createtable(state, 1, 2);
    pushWidget(state, "box");
    if (opts != 0 and c.lua_getfield(state, opts, "title") == c.LUA_TSTRING) c.lua_setfield(state, -2, "title") else if (opts != 0) c.lua_settop(state, -2);
    c.lua_createtable(state, 0, 4);
    pushWidget(state, "list");
    c.lua_pushvalue(state, 1);
    c.lua_setfield(state, -2, "items");
    c.lua_pushboolean(state, 1);
    c.lua_setfield(state, -2, "filter");
    if (opts != 0 and c.lua_getfield(state, opts, "selected") != c.LUA_TNIL) c.lua_setfield(state, -2, "selected") else if (opts != 0) c.lua_settop(state, -2);
    c.lua_rawseti(state, -2, 1);
    return openDialog(state, .select, function);
}

fn uiConfirm(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    c.luaL_checkany(state, 1);
    c.lua_settop(state, 2);
    c.lua_createtable(state, 1, 1);
    pushWidget(state, "box");
    c.lua_createtable(state, 2, 1);
    pushWidget(state, "column");
    c.lua_pushvalue(state, 1);
    c.lua_rawseti(state, -2, 1);
    c.lua_createtable(state, 0, 3);
    pushWidget(state, "list");
    c.lua_createtable(state, 2, 0);
    lua.pushString(state, "Yes");
    c.lua_rawseti(state, -2, 1);
    lua.pushString(state, "No");
    c.lua_rawseti(state, -2, 2);
    c.lua_setfield(state, -2, "items");
    c.lua_pushinteger(state, 2);
    c.lua_setfield(state, -2, "selected");
    c.lua_rawseti(state, -2, 2);
    c.lua_rawseti(state, -2, 1);
    return openDialog(state, .confirm, 2);
}

fn uiAsk(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    var len: usize = 0;
    _ = c.luaL_checklstring(state, 1, &len);
    const opts: c_int = if (c.lua_type(state, 2) == c.LUA_TTABLE) 2 else 0;
    const function: c_int = if (opts != 0 or c.lua_isnoneornil(state, 2)) 3 else 2;
    c.lua_settop(state, 3);
    c.lua_createtable(state, 1, 2);
    pushWidget(state, "box");
    c.lua_pushvalue(state, 1);
    c.lua_setfield(state, -2, "title");
    c.lua_createtable(state, 0, 3);
    pushWidget(state, "field");
    if (opts != 0) inline for (.{ "value", "placeholder" }) |name| {
        if (c.lua_getfield(state, opts, name) != c.LUA_TNIL) c.lua_setfield(state, -2, name) else c.lua_settop(state, -2);
    };
    c.lua_rawseti(state, -2, 1);
    return openDialog(state, .ask, function);
}

const WidgetRun = struct {
    arena: Allocator,
    status: widgets.Status,
    session: []const u8 = "",
    kind: Kind,
    rows: []const widgets.Row = &.{},
    borders: [2]widgets.Row = .{ &.{}, &.{} },
    expires_ms: ?i64 = null,

    const Kind = enum {
        footer,
        editor,

        fn who(self: Kind) []const u8 {
            return switch (self) {
                .footer => "jig.ui.footer",
                .editor => "jig.ui.editor",
            };
        }
    };

    fn body(vm: *lua.Vm, self: *WidgetRun) void {
        const state = vm.state;
        const who = self.kind.who();
        _ = c.lua_getglobal(state, "jig");
        if (c.lua_getfield(state, -1, "ui") != c.LUA_TTABLE) lua.raise(state, "jig.ui must be a table", .{});
        if (c.lua_getfield(state, -1, @tagName(self.kind)) != c.LUA_TFUNCTION) {
            lua.raise(state, "{s} must be a function", .{who});
        }
        pushContext(state, self.status);
        if (self.session.len > 0) setString(state, "session", self.session);
        c.lua_callk(state, 1, 2, 0, null);
        switch (c.lua_type(state, -1)) {
            c.LUA_TNIL => {},
            c.LUA_TTABLE => {
                switch (c.lua_getfield(state, -1, "expires")) {
                    c.LUA_TNIL => {},
                    c.LUA_TNUMBER => self.expires_ms = @intFromFloat(std.math.clamp(c.lua_tonumberx(state, -1, null) * std.time.ms_per_s, 0, 1e15)),
                    else => lua.raise(state, "{s}: expires must be a number", .{who}),
                }
                c.lua_settop(state, -2);
            },
            else => lua.raise(state, "{s}: the second value must be a table", .{who}),
        }
        c.lua_settop(state, -2);
        if (c.lua_type(state, -1) != c.LUA_TTABLE) {
            lua.raise(state, "{s} must return {s}", .{ who, switch (self.kind) {
                .footer => "a list of rows",
                .editor => "a table with top and bottom",
            } });
        }
        switch (self.kind) {
            .footer => {
                const rows = self.arena.alloc(widgets.Row, c.lua_rawlen(state, -1)) catch outOfMemory(state);
                for (rows, 1..) |*row, number| {
                    var buffer: [32]u8 = undefined;
                    _ = c.lua_rawgeti(state, -1, @intCast(number));
                    row.* = self.readRow(state, std.mem.print(&buffer, "row {d}", .{number}) catch unreachable);
                    c.lua_settop(state, -2);
                }
                self.rows = rows;
            },
            .editor => inline for (.{ "top", "bottom" }, 0..) |name, index| {
                if (c.lua_getfield(state, -1, name) != c.LUA_TNIL) self.borders[index] = self.readRow(state, name);
                c.lua_settop(state, -2);
            },
        }
    }

    /// Reads the row on top of the stack, which `place` names in messages.
    fn readRow(self: *WidgetRun, state: State, place: []const u8) widgets.Row {
        const arena = self.arena;
        const who = self.kind.who();
        if (c.lua_type(state, -1) != c.LUA_TTABLE) {
            lua.raise(state, "{s}: {s} must be a list of segments", .{ who, place });
        }
        const segments = arena.alloc(tools.content.Content, c.lua_rawlen(state, -1)) catch outOfMemory(state);
        for (segments, 1..) |*segment, number| {
            switch (c.lua_rawgeti(state, -1, @intCast(number))) {
                c.LUA_TSTRING, c.LUA_TNUMBER => segment.* = arena.dupe(tools.content.Span, &.{self.readSpan(state, place, number)}) catch outOfMemory(state),
                c.LUA_TTABLE => {
                    const spans = arena.alloc(tools.content.Span, c.lua_rawlen(state, -1)) catch outOfMemory(state);
                    for (spans, 1..) |*span, index| {
                        _ = c.lua_rawgeti(state, -1, @intCast(index));
                        span.* = self.readSpan(state, place, number);
                        c.lua_settop(state, -2);
                    }
                    segment.* = spans;
                },
                else => lua.raise(state, "{s}: segment {d} of {s} must be a string or a list of spans", .{ who, number, place }),
            }
            c.lua_settop(state, -2);
        }
        return segments;
    }

    /// Reads the span on top of the stack: a string, or `{ text, attrs }`.
    fn readSpan(self: *WidgetRun, state: State, place: []const u8, segment: usize) tools.content.Span {
        const arena = self.arena;
        const who = self.kind.who();
        switch (c.lua_type(state, -1)) {
            c.LUA_TSTRING, c.LUA_TNUMBER => return .{ .text = arena.dupe(u8, lua.string(state, -1).?) catch outOfMemory(state) },
            c.LUA_TTABLE => {},
            else => lua.raise(state, "{s}: a span in segment {d} of {s} must be a string or {{ text, attrs }}", .{ who, segment, place }),
        }
        var span: tools.content.Span = .{ .text = "" };
        switch (c.lua_rawgeti(state, -1, 1)) {
            c.LUA_TSTRING, c.LUA_TNUMBER => span.text = arena.dupe(u8, lua.string(state, -1).?) catch outOfMemory(state),
            else => lua.raise(state, "{s}: a span in segment {d} of {s} has no text", .{ who, segment, place }),
        }
        c.lua_settop(state, -2);
        switch (c.lua_rawgeti(state, -1, 2)) {
            c.LUA_TNIL => {},
            c.LUA_TTABLE => span.style = self.readAttrs(state, place, segment),
            else => lua.raise(state, "{s}: the attributes of a span in segment {d} of {s} must be a table", .{ who, segment, place }),
        }
        c.lua_settop(state, -2);
        return span;
    }

    /// Reads the attributes of a span, on top of the stack.
    fn readAttrs(self: *WidgetRun, state: State, place: []const u8, segment: usize) tools.content.Style {
        const who = self.kind.who();
        var style: tools.content.Style = .{};
        c.lua_pushnil(state);
        while (c.lua_next(state, -2) != 0) : (c.lua_settop(state, -2)) {
            const key = if (c.lua_type(state, -2) == c.LUA_TSTRING) lua.string(state, -2).? else "";
            if (std.mem.eql(u8, key, "role")) {
                const name = if (c.lua_type(state, -1) == c.LUA_TSTRING) lua.string(state, -1).? else lua.raise(state, "{s}: a role must be a string", .{who});
                style.role = tools.content.Role.parse(name) orelse lua.raise(state, "{s}: unknown role {s}", .{ who, name });
            } else if (std.mem.eql(u8, key, "bold")) {
                style.bold = c.lua_toboolean(state, -1) != 0;
            } else if (std.mem.eql(u8, key, "italic")) {
                style.italic = c.lua_toboolean(state, -1) != 0;
            } else if (std.mem.eql(u8, key, "spinner")) {
                style.spinner = .{ .interval_ms = spinnerInterval(state, -1, who) };
            } else if (std.mem.eql(u8, key, "gutter")) {
                style.gutter = c.lua_toboolean(state, -1) != 0;
            } else {
                lua.raise(state, "{s}: a span in segment {d} of {s} has an unknown attribute {s}", .{ who, segment, place, key });
            }
        }
        return style;
    }
};

const events = [_][:0]const u8{ "before_request", "tool_call", "tool_result", "run_end", "ui_attach" };

const LuaHook = struct {
    host: *Host,
    name: []const u8,
    function: c_int,
};

fn on(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    const host = Host.of(state);
    const builder = host.builder orelse lua.raise(state, "jig.on: only available during init", .{});
    const arena = host.kept.allocator();
    const event = c.luaL_checkoption(state, 1, null, &[_:null][*c]const u8{ events[0], events[1], events[2], events[3], events[4] });
    c.luaL_checktype(state, 2, c.LUA_TFUNCTION);

    // The hook has the name of the place that added it.
    c.luaL_where(state, 1);
    const place = std.mem.trimEnd(u8, lua.string(state, -1) orelse "", ": ");
    const name = arena.dupe(u8, if (place.len > 0) place else "lua") catch outOfMemory(state);
    c.lua_settop(state, 2);

    const kept = arena.create(LuaHook) catch outOfMemory(state);
    kept.* = .{ .host = host, .name = name, .function = c.luaL_ref(state, c.LUA_REGISTRYINDEX) };
    var hook: registry.Hook = .{ .name = name, .ctx = kept };
    switch (event) {
        0 => hook.before_request = beforeRequest,
        1 => hook.tool_call = checkCall,
        2 => hook.tool_result = changeResult,
        3 => hook.run_end = runEnd,
        else => hook.ui_attach = attachUi,
    }
    builder.hook(hook) catch outOfMemory(state);
    return 0;
}

fn setString(state: State, comptime key: [:0]const u8, text: []const u8) void {
    lua.pushString(state, text);
    c.lua_setfield(state, -2, key);
}

fn pushList(state: State, items: []const []const u8) void {
    c.lua_createtable(state, @intCast(items.len), 0);
    for (items, 1..) |item, index| {
        lua.pushString(state, item);
        c.lua_rawseti(state, -2, @intCast(index));
    }
}

fn pushCall(state: State, arena: Allocator, call: registry.Call) void {
    c.lua_createtable(state, 0, 2);
    setString(state, "name", call.name);
    // Arguments that are not JSON stay away, and the hook sees a call without them.
    if (std.json.parseFromSliceLeaky(std.json.Value, arena, call.args_json, .{})) |args| {
        lua.pushJson(state, args);
        c.lua_setfield(state, -2, "args");
    } else |_| {}
}

const HookRun = struct {
    hook: *const LuaHook,
    arena: Allocator,
    diagnostics: *registry.Diagnostics,
    about: tools.Context.Metadata = .{},
    prompt: ?*registry.Prompt = null,
    call: ?registry.Call = null,
    result: ?*tools.Result = null,
    ui: ?*registry.Ui = null,
    reason: ?[]const u8 = null,
    wait: ?u32 = null,
    answered: Io.Event = .unset,
    /// Original encoded JSON parameters per tool, used to skip re-encoding unchanged schemas.
    given: []const []const u8 = &.{},

    fn dupe(self: *HookRun, state: State, text: []const u8) []const u8 {
        return self.arena.dupe(u8, text) catch outOfMemory(state);
    }

    /// Pushes the hook and its context.
    fn function(self: *HookRun, state: State) void {
        _ = c.lua_rawgeti(state, c.LUA_REGISTRYINDEX, self.hook.function);
        pushBase(state, self.hook.host, self.about, 0);
    }

    fn beforeStart(self: *HookRun, state: State) u16 {
        const prompt = self.prompt.?;
        c.lua_createtable(state, 0, 2);
        pushSections(state, prompt.sections);
        c.lua_setfield(state, -2, "prompt");
        const given = self.arena.alloc([]const u8, prompt.tools.len) catch outOfMemory(state);
        self.given = given;
        c.lua_createtable(state, 0, @intCast(@min(prompt.tools.len, std.math.maxInt(c_int))));
        for (prompt.tools, given) |definition, *json| {
            c.lua_createtable(state, 0, 3);
            setString(state, "description", definition.description);
            const parameters = std.json.parseFromSliceLeaky(std.json.Value, self.arena, definition.parameters_json, .{}) catch |err| switch (err) {
                error.OutOfMemory => outOfMemory(state),
                else => std.json.Value{ .object = .empty },
            };
            lua.pushJson(state, parameters);
            json.* = encode(state, self.arena, -1, "parameters");
            c.lua_setfield(state, -2, "parameters");
            pushList(state, definition.prompt);
            c.lua_setfield(state, -2, "prompt");
            c.lua_setfield(state, -2, self.dupeZ(state, definition.name));
        }
        c.lua_setfield(state, -2, "tools");
        self.function(state);
        c.lua_pushvalue(state, 1);
        return 2;
    }

    fn beforeFinish(self: *HookRun, state: State, _: c_int) void {
        const prompt = self.prompt.?;
        if (c.lua_getfield(state, 1, "prompt") != c.LUA_TTABLE) {
            lua.raise(state, "event.prompt must be a table", .{});
        }
        prompt.sections = readSections(state, self.arena, c.lua_gettop(state), "event.prompt", 0, 0);
        c.lua_settop(state, 1);
        if (c.lua_getfield(state, 1, "tools") != c.LUA_TTABLE) {
            lua.raise(state, "event.tools must be a table", .{});
        }
        prompt.tools = self.readTools(state, self.given);
    }

    fn dupeZ(self: *HookRun, state: State, text: []const u8) [:0]const u8 {
        return self.arena.dupeSentinel(u8, text, 0) catch outOfMemory(state);
    }

    /// The tools of the request that the table on top of the stack keeps,
    /// in their order. `given` holds the JSON of the parameters of each, as
    /// the hook got them.
    fn readTools(self: *HookRun, state: State, given: []const []const u8) []const tools.Definition {
        const list = c.lua_gettop(state);
        const offered = self.prompt.?.tools;
        c.lua_pushnil(state);
        while (c.lua_next(state, list) != 0) : (c.lua_settop(state, -2)) {
            const name = if (c.lua_type(state, -2) == c.LUA_TSTRING) lua.string(state, -2).? else "";
            for (offered) |definition| {
                if (std.mem.eql(u8, definition.name, name)) break;
            } else lua.raise(state, "event.tools.{s} is not a tool of the request", .{name});
        }
        var kept: std.ArrayList(tools.Definition) = .empty;
        for (offered, given) |definition, json| {
            const name = self.dupeZ(state, definition.name);
            const kind = c.lua_getfield(state, list, name);
            defer c.lua_settop(state, list);
            if (kind == c.LUA_TNIL) continue;
            if (kind != c.LUA_TTABLE) lua.raise(state, "event.tools.{s} must be a table", .{name});
            const entry = c.lua_gettop(state);
            const who = self.arena.print("event.tools.{s}", .{name}) catch outOfMemory(state);
            var changed = definition;
            if (c.lua_getfield(state, entry, "description") != c.LUA_TSTRING) {
                lua.raise(state, "{s}.description must be a string", .{who});
            }
            changed.description = utf8Text(state, self.arena, lua.string(state, -1).?);
            if (c.lua_getfield(state, entry, "parameters") != c.LUA_TTABLE) {
                lua.raise(state, "{s}.parameters must be a table", .{who});
            }
            const parameters = encode(state, self.arena, -1, who);
            if (!std.mem.eql(u8, parameters, json)) changed.parameters_json = parameters;
            if (c.lua_getfield(state, entry, "prompt") != c.LUA_TTABLE) {
                lua.raise(state, "{s}.prompt must be a list of strings", .{who});
            }
            const lines = self.arena.alloc([]const u8, c.lua_rawlen(state, -1)) catch outOfMemory(state);
            for (lines, 1..) |*line, position| {
                if (c.lua_rawgeti(state, -1, @intCast(position)) != c.LUA_TSTRING) {
                    lua.raise(state, "{s}.prompt must be a list of strings", .{who});
                }
                line.* = utf8Text(state, self.arena, lua.string(state, -1).?);
                c.lua_settop(state, -2);
            }
            changed.prompt = lines;
            kept.append(self.arena, changed) catch outOfMemory(state);
        }
        return kept.items;
    }

    fn attachStart(self: *HookRun, state: State) u16 {
        const ui = self.ui.?;
        c.lua_createtable(state, 0, 2);
        setString(state, "name", ui.name);
        const options = std.json.parseFromSliceLeaky(std.json.Value, self.arena, ui.options_json, .{}) catch |err| switch (err) {
            error.OutOfMemory => outOfMemory(state),
            else => std.json.Value{ .object = .empty },
        };
        lua.pushJson(state, options);
        c.lua_setfield(state, 1, "options");
        self.function(state);
        c.lua_pushvalue(state, 1);
        return 2;
    }

    fn attachFinish(self: *HookRun, state: State, _: c_int) void {
        _ = c.lua_getfield(state, 1, "options");
        self.ui.?.options_json = encode(state, self.arena, -1, "ui.options");
    }

    fn checkStart(self: *HookRun, state: State) u16 {
        self.function(state);
        pushCall(state, self.arena, self.call.?);
        return 2;
    }

    fn checkFinish(self: *HookRun, state: State, results: c_int) void {
        keepFirst(state, results);
        if (c.lua_type(state, -1) == c.LUA_TSTRING) {
            self.reason = self.dupe(state, lua.string(state, -1).?);
        } else if (overlayId(state, -1)) |id| {
            if (self.hook.host.registerWait(state, id, self.hook.name, &self.answered)) |reason| {
                self.reason = reason;
            } else {
                self.wait = id;
            }
        }
    }

    fn changeStart(self: *HookRun, state: State) u16 {
        const result = self.result.?;
        c.lua_createtable(state, 0, 3);
        pushCall(state, self.arena, self.call.?);
        c.lua_setfield(state, -2, "call");
        setString(state, "text", result.text);
        c.lua_pushboolean(state, @intFromBool(result.is_error));
        c.lua_setfield(state, -2, "is_error");
        self.function(state);
        c.lua_pushvalue(state, 1);
        return 2;
    }

    fn changeFinish(self: *HookRun, state: State, _: c_int) void {
        const result = self.result.?;
        if (c.lua_getfield(state, 1, "text") != c.LUA_TSTRING) {
            lua.raise(state, "event.text must be a string", .{});
        }
        const text = lua.string(state, -1).?;
        const is_error = c.lua_getfield(state, 1, "is_error") == c.LUA_TBOOLEAN and c.lua_toboolean(state, -1) != 0;
        if (!std.mem.eql(u8, text, result.text)) {
            // Reset summary, details, and images so the UI matches the modified text.
            result.* = tools.plainResult(self.arena, self.dupe(state, text), is_error);
        } else {
            result.is_error = is_error;
        }
    }

    fn endStart(self: *HookRun, state: State) u16 {
        self.function(state);
        c.lua_createtable(state, 0, 0);
        return 2;
    }

    fn endFinish(_: *HookRun, _: State, _: c_int) void {}

    fn run(
        self: *HookRun,
        comptime pushes: fn (self: *HookRun, state: State) u16,
        comptime reads: fn (self: *HookRun, state: State, results: c_int) void,
    ) error{Lua}!void {
        const Steps = struct {
            fn start(ctx: *anyopaque, state: State) ?u16 {
                return pushes(@ptrCast(@alignCast(ctx)), state);
            }
            fn finish(ctx: *anyopaque, state: State, results: c_int) void {
                reads(@ptrCast(@alignCast(ctx)), state, results);
            }
        };
        const host = self.hook.host;
        // The hook fails, so nothing waits for its dialog.
        errdefer if (self.wait) |id| {
            host.dropWait(id);
            self.wait = null;
        };
        var work: Host.Job = undefined;
        work.init(host, .hook, host.abort);
        defer work.deinit();
        host.runWith(&work, Steps, self) catch |err| {
            self.diagnostics.set(work.message());
            return err;
        };
        // Treat caught interrupts/timeouts as failures for call-controlling hooks.
        if (self.call != null) if (work.request.stopped) |stop| {
            self.diagnostics.set(switch (stop) {
                .interrupted => "interrupted",
                .timed_out => "timed out",
            });
            return error.Lua;
        };
    }
};

fn keepFirst(state: State, results: c_int) void {
    if (results == 0) {
        c.lua_pushnil(state);
        return;
    }
    c.lua_settop(state, c.lua_gettop(state) - results + 1);
}

fn addPrompt(
    ctx: ?*anyopaque,
    arena: Allocator,
    prompt: *registry.Prompt,
    diagnostics: *registry.Diagnostics,
) anyerror!void {
    const host: *Host = @ptrCast(@alignCast(ctx.?));
    var work: Host.Job = undefined;
    work.init(host, .hook, host.abort);
    defer work.deinit();
    var read: PromptRead = .{ .arena = arena, .prompt = prompt };
    host.runBody(&work, PromptRead, PromptRead.body, &read) catch |err| {
        diagnostics.set(work.message());
        return err;
    };
}

const PromptRead = struct {
    arena: Allocator,
    prompt: *registry.Prompt,

    fn body(vm: *lua.Vm, self: *PromptRead) void {
        const state = vm.state;
        _ = c.lua_getglobal(state, "jig");
        if (c.lua_getfield(state, -1, "prompt") != c.LUA_TTABLE) return;
        const added = readSections(state, self.arena, c.lua_gettop(state), "jig.prompt", 0, 0);
        for (added) |section| {
            if (std.mem.eql(u8, section.name, "jig")) lua.raise(state, "jig.prompt cannot hold a section named jig", .{});
        }
        self.prompt.sections = std.mem.concat(self.arena, system_prompt.Section, &.{ self.prompt.sections, added }) catch outOfMemory(state);
    }
};

fn pushSections(state: State, sections: []const system_prompt.Section) void {
    c.luaL_checkstack(state, 4, "the prompt is nested too deep");
    c.lua_createtable(state, 0, @intCast(@min(sections.len, std.math.maxInt(c_int))));
    for (sections) |section| {
        lua.pushString(state, section.name);
        pushSections(state, section.sections);
        for (section.lines, 1..) |line, position| {
            lua.pushString(state, line);
            c.lua_rawseti(state, -2, @intCast(position));
        }
        c.lua_rawset(state, -3);
    }
}

const max_depth = 16;

fn readSections(state: State, arena: Allocator, index: c_int, who: []const u8, depth: usize, lines: usize) []const system_prompt.Section {
    if (depth == max_depth) lua.raise(state, "{s} is nested too deep", .{who});
    var out: std.ArrayList(system_prompt.Section) = .empty;
    c.lua_pushnil(state);
    while (c.lua_next(state, index) != 0) : (c.lua_settop(state, -2)) {
        if (c.lua_type(state, -2) != c.LUA_TSTRING) {
            var is_number: c_int = 0;
            const line = c.lua_tointegerx(state, -2, &is_number);
            if (is_number != 0 and line >= 1 and line <= lines) continue;
            if (depth == 0) lua.raise(state, "{s} holds only sections by name", .{who});
            lua.raise(state, "{s}: a key must be a name or the number of a line", .{who});
        }
        const name = utf8Text(state, arena, lua.string(state, -2).?);
        const inner = arena.print("{s}.{s}", .{ who, name }) catch outOfMemory(state);
        out.append(arena, readSection(state, arena, c.lua_gettop(state), name, inner, depth + 1)) catch outOfMemory(state);
    }
    return out.items;
}

fn readSection(state: State, arena: Allocator, index: c_int, name: []const u8, who: []const u8, depth: usize) system_prompt.Section {
    switch (c.lua_type(state, index)) {
        c.LUA_TSTRING => {
            const line = utf8Text(state, arena, lua.string(state, index).?);
            return .{ .name = name, .lines = arena.dupe([]const u8, &.{line}) catch outOfMemory(state) };
        },
        c.LUA_TTABLE => {},
        else => lua.raise(state, "{s} must be a string or a table", .{who}),
    }
    const lines = arena.alloc([]const u8, c.lua_rawlen(state, index)) catch outOfMemory(state);
    for (lines, 1..) |*line, position| {
        if (c.lua_rawgeti(state, index, @intCast(position)) != c.LUA_TSTRING) {
            lua.raise(state, "{s}[{d}] must be a string", .{ who, position });
        }
        line.* = utf8Text(state, arena, lua.string(state, -1).?);
        c.lua_settop(state, -2);
    }
    return .{ .name = name, .lines = lines, .sections = readSections(state, arena, index, who, depth, lines.len) };
}

fn utf8Text(state: State, arena: Allocator, text: []const u8) []const u8 {
    if (std.unicode.utf8ValidateSlice(text)) return arena.dupe(u8, text) catch outOfMemory(state);
    return arena.print("{f}", .{std.unicode.fmtUtf8(text)}) catch outOfMemory(state);
}

fn beforeRequest(
    ctx: ?*anyopaque,
    arena: Allocator,
    prompt: *registry.Prompt,
    diagnostics: *registry.Diagnostics,
) anyerror!void {
    var run: HookRun = .{
        .hook = @ptrCast(@alignCast(ctx.?)),
        .arena = arena,
        .diagnostics = diagnostics,
        .prompt = prompt,
        .about = prompt.run,
    };
    try run.run(HookRun.beforeStart, HookRun.beforeFinish);
}

fn checkCall(
    ctx: ?*anyopaque,
    arena: Allocator,
    call: registry.Call,
    diagnostics: *registry.Diagnostics,
) anyerror!?[]const u8 {
    var run: HookRun = .{
        .hook = @ptrCast(@alignCast(ctx.?)),
        .arena = arena,
        .diagnostics = diagnostics,
        .call = call,
        .about = call.run,
    };
    try run.run(HookRun.checkStart, HookRun.checkFinish);
    if (run.wait) |id| return run.hook.host.awaitOverlay(arena, id, &run.answered, run.hook.host.abort);
    return run.reason;
}

fn changeResult(
    ctx: ?*anyopaque,
    arena: Allocator,
    call: registry.Call,
    result: *tools.Result,
    diagnostics: *registry.Diagnostics,
) anyerror!void {
    var run: HookRun = .{
        .hook = @ptrCast(@alignCast(ctx.?)),
        .arena = arena,
        .diagnostics = diagnostics,
        .call = call,
        .result = result,
        .about = call.run,
    };
    try run.run(HookRun.changeStart, HookRun.changeFinish);
}

fn attachUi(
    ctx: ?*anyopaque,
    arena: Allocator,
    ui: *registry.Ui,
    diagnostics: *registry.Diagnostics,
) anyerror!void {
    var run: HookRun = .{ .hook = @ptrCast(@alignCast(ctx.?)), .arena = arena, .diagnostics = diagnostics, .ui = ui };
    try run.run(HookRun.attachStart, HookRun.attachFinish);
}

fn runEnd(ctx: ?*anyopaque, diagnostics: *registry.Diagnostics) anyerror!void {
    const hook: *const LuaHook = @ptrCast(@alignCast(ctx.?));
    var arena_state: std.heap.ArenaAllocator = .init(hook.host.gpa);
    defer arena_state.deinit();
    var run: HookRun = .{ .hook = hook, .arena = arena_state.allocator(), .diagnostics = diagnostics };
    try run.run(HookRun.endStart, HookRun.endFinish);
}

fn notify(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    const host = Host.of(state);
    var len: usize = 0;
    const text = c.luaL_checklstring(state, 1, &len)[0..len];
    const level: tools.Notify.Level = switch (c.luaL_checkoption(state, 2, "info", &[_:null][*c]const u8{ "info", "error" })) {
        0 => .info,
        else => .err,
    };
    if (host.sink) |sink| {
        sink.send(sink.ctx, level, text);
    } else {
        host.note(level, "{s}", .{text}) catch outOfMemory(state);
    }
    return 0;
}

/// Raises a Lua error when the table at `index` has a key that is not a
/// field of `T`, or lacks a field that `T` requires.
fn checkFields(state: State, index: c_int, comptime T: type, who: []const u8) void {
    c.luaL_checktype(state, index, c.LUA_TTABLE);
    const info = @typeInfo(T).@"struct";
    c.lua_pushnil(state);
    while (c.lua_next(state, index) != 0) {
        c.lua_settop(state, -2);
        const key = if (c.lua_type(state, -1) == c.LUA_TSTRING) lua.string(state, -1).? else lua.raise(state, "{s}: a field name must be a string", .{who});
        const known = inline for (info.field_names) |name| {
            if (std.mem.eql(u8, key, name)) break true;
        } else false;
        if (!known) {
            lua.raise(state, "{s}: unknown field {s}", .{ who, key });
        }
    }
    inline for (info.field_names, info.field_types, info.field_attrs) |name, Field, attrs| {
        if (attrs.defaultValue(Field) == null) {
            if (c.lua_getfield(state, index, name) == c.LUA_TNIL) {
                lua.raise(state, "{s}: " ++ name ++ " is required", .{who});
            }
            c.lua_settop(state, -2);
        }
    }
}

/// The table at `index` as a `T`.
fn readAt(state: State, arena: Allocator, index: c_int, comptime T: type, who: []const u8) T {
    checkFields(state, index, T, who);
    const text = encode(state, arena, index, who);
    return std.json.parseFromSliceLeaky(T, arena, text, .{}) catch |err| switch (err) {
        error.OutOfMemory => outOfMemory(state),
        error.UnknownField => lua.raise(state, "{s}: a table in it has a field that jig does not know", .{who}),
        error.MissingField => lua.raise(state, "{s}: a table in it lacks a required field", .{who}),
        else => lua.raise(state, "{s}: a field has a value of the wrong type ({t})", .{ who, err }),
    };
}

/// `jig.model` and `jig.thinking`, which the metatable of `jig` serves so
/// that a write reaches the core.
fn jigIndex(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    const host = Host.of(state);
    const key = lua.string(state, 2) orelse "";
    if (std.mem.eql(u8, key, "actions")) {
        pushActions(state, host);
        return 1;
    }
    const current = host.current();
    if (std.mem.eql(u8, key, "model")) {
        lua.pushString(state, current.model);
    } else if (std.mem.eql(u8, key, "thinking")) {
        lua.pushString(state, @tagName(current.level));
    } else {
        c.lua_pushnil(state);
    }
    return 1;
}

fn jigNewIndex(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    const host = Host.of(state);
    const key = lua.string(state, 2) orelse "";
    var model: ?[]const u8 = null;
    var level: ?models.Level = null;
    if (std.mem.eql(u8, key, "model")) {
        if (c.lua_type(state, 3) != c.LUA_TSTRING) lua.raise(state, "jig.model must be a string", .{});
        model = lua.string(state, 3).?;
    } else if (std.mem.eql(u8, key, "thinking")) {
        const text = if (c.lua_type(state, 3) == c.LUA_TSTRING) lua.string(state, 3).? else "";
        level = std.meta.stringToEnum(models.Level, text) orelse
            lua.raise(state, "jig.thinking must be one of off, low, medium, high, max", .{});
    } else if (std.mem.eql(u8, key, "actions")) {
        lua.raise(state, "jig.actions cannot be set; use jig.bind for keys", .{});
    } else {
        c.lua_rawset(state, 1);
        return 0;
    }
    const selector = host.selector orelse {
        if (model) |name| host.start_model = host.kept.allocator().dupe(u8, name) catch outOfMemory(state);
        if (level) |given| host.start_thinking = given;
        return 0;
    };
    selector.set(selector.ctx, model, level) catch |err| {
        const name = model orelse "";
        switch (err) {
            error.UnknownModel => lua.raise(state, "jig.model: unknown model {s}", .{name}),
            error.AmbiguousModel => lua.raise(state, "jig.model: the model {s} is in more than one provider; name it as provider/name", .{name}),
            error.ProviderUnavailable => lua.raise(state, "jig.model: the provider of {s} is not available", .{name}),
            error.NoModel => lua.raise(state, "jig.thinking: no model can be used yet", .{}),
        }
    };
    return 0;
}

fn jsonEncode(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    c.luaL_checkany(state, 1);
    lua.pushString(state, encode(state, Host.of(state).jobArena(), 1, "jig.json.encode"));
    return 1;
}

fn jsonDecode(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    var len: usize = 0;
    const text = c.luaL_checklstring(state, 1, &len)[0..len];
    const arena = Host.of(state).jobArena();
    const value = std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{}) catch |err| switch (err) {
        error.OutOfMemory => outOfMemory(state),
        else => lua.raise(state, "jig.json.decode: the text is not JSON", .{}),
    };
    if (value == .null) lua.pushNull(state) else lua.pushJson(state, value);
    return 1;
}

fn jsonArray(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    if (c.lua_type(state, 1) <= c.LUA_TNIL) {
        c.lua_settop(state, 0);
        c.lua_createtable(state, 0, 0);
    } else {
        c.luaL_checktype(state, 1, c.LUA_TTABLE);
        c.lua_settop(state, 1);
    }
    lua.markArray(state, 1);
    return 1;
}

const testing = std.testing;
const helpers = @import("testing.zig");
const Agent = @import("agent/agent.zig").Agent;

/// A host with a registry builder. Do not move it after `init`.
pub const TestHost = struct {
    arena_state: std.heap.ArenaAllocator,
    builder: registry.Registry.Builder,
    host: *Host,
    dir: tools.TestDir,
    /// The registry that `call` runs in, with every tool.
    made: registry.Registry = undefined,

    pub fn init(self: *TestHost, options: Options) !void {
        self.arena_state = .init(testing.allocator);
        self.builder = try .init(self.arena_state.allocator());
        self.host = try Host.create(testing.allocator, testing.io, &self.builder, options);
        self.dir = try tools.TestDir.init();
    }

    pub fn deinit(self: *TestHost) void {
        self.dir.deinit();
        self.host.destroy();
        self.arena_state.deinit();
        self.* = undefined;
    }

    /// Runs `source` as `init.lua`.
    pub fn load(self: *TestHost, source: []const u8) !void {
        try self.host.loadSource(source, "@init.lua");
    }

    /// Runs `source`, which must give no notice.
    pub fn loadClean(self: *TestHost, source: []const u8) !void {
        const before = self.host.notices.items.len;
        try self.load(source);
        if (self.host.notices.items.len > before) {
            std.debug.print("unexpected notice: {s}\n", .{self.host.notices.items[before].text});
            return error.TestUnexpectedResult;
        }
    }

    /// Runs `source`, which `abort` stops, and fails when it fails.
    pub fn loadWith(self: *TestHost, source: []const u8, abort: *const Abort) !void {
        var run: Host.SourceRun = .{ .source = source, .name = "=test" };
        var work: Host.Job = undefined;
        work.init(self.host, .task, abort);
        defer work.deinit();
        work.request.ctx = &run;
        work.request.start = Host.SourceRun.start;
        self.host.lua_actor.call(&work.request);
        if (work.request.message()) |message| {
            std.debug.print("unexpected error: {s}\n", .{message});
            return error.TestUnexpectedResult;
        }
    }

    pub fn call(self: *TestHost, name: []const u8, args_json: []const u8) tools.Result {
        self.made = self.builder.registry();
        var ctx = self.dir.context();
        ctx.tools = .{ .registry = &self.made };
        return self.made.call(ctx, self.dir.arena(), name, args_json);
    }

    fn lastNotice(self: *TestHost) []const u8 {
        const items = self.host.notices.items;
        return if (items.len == 0) "" else items[items.len - 1].text;
    }
};

/// A shell command in the Lua global `gate`, which runs until other Lua code
/// opens the gate, or fails after 5 s. Do not move it after `init`.
pub const CommandGate = struct {
    environ: std.process.Environ.Map,

    pub fn init(self: *CommandGate, t: *TestHost) !void {
        self.environ = .init(testing.allocator);
        errdefer self.environ.deinit();
        try self.environ.put("PATH", "/usr/bin:/bin");
        t.host.cwd = t.dir.root;
        t.host.environ = &self.environ;
        try t.loadClean(
            \\gate = "touch started; for i in $(seq 500); do [ -e gate ] && exit 0; sleep 0.01; done; exit 1"
        );
    }

    pub fn deinit(self: *CommandGate) void {
        self.environ.deinit();
        self.* = undefined;
    }

    /// Waits until the command started, then opens the gate from Lua code.
    pub fn open(_: *CommandGate, t: *TestHost) !void {
        try waitForFile(t, "started");
        try t.loadClean("assert(jig.fs.write('gate', ''))");
    }
};

/// Waits up to 5 s until the file `name` of the test directory exists.
pub fn waitForFile(t: *TestHost, name: []const u8) !void {
    const path = try Io.Dir.path.join(testing.allocator, &.{ t.dir.root, name });
    defer testing.allocator.free(path);
    const deadline = Io.Clock.awake.now(testing.io).addDuration(.fromSeconds(5));
    while (Io.Dir.cwd().access(testing.io, path, .{})) |_| break else |_| {
        if (Io.Clock.awake.now(testing.io).compare(.gt, deadline)) return error.TestUnexpectedResult;
        try testing.io.sleep(.fromMilliseconds(1), .awake);
    }
}

test "Lua tool exposes schema, receives table args and returns text" {
    var t: TestHost = undefined;
    try t.init(.{});
    defer t.deinit();
    try t.loadClean(
        \\jig.tool {
        \\  name = "greet",
        \\  description = "Greets.",
        \\  parameters = { type = "object", properties = { who = { type = "string" } }, required = { "who" } },
        \\  execute = function(ctx, args)
        \\    assert(ctx.tools.greet == nil)
        \\    return "hello " .. args.who .. " " .. #args.list
        \\  end,
        \\}
        \\jig.tool { name = "quiet", execute = function() end }
    );
    const made = t.builder.registry();
    try testing.expectEqual(7, made.definitions.len);
    const greet = made.definitions[5];
    try testing.expectEqualStrings("greet", greet.name);
    try testing.expectEqualStrings("Greets.", greet.description);
    const schema = try std.json.parseFromSliceLeaky(std.json.Value, t.dir.arena(), greet.parameters_json, .{});
    try testing.expectEqualStrings("string", schema.object.get("properties").?.object.get("who").?.object.get("type").?.string);
    try testing.expectEqualStrings("who", schema.object.get("required").?.array.items[0].string);
    try testing.expectEqualStrings("{\"type\":\"object\",\"properties\":{}}", made.definitions[6].parameters_json);

    const result = t.call("greet", "{\"who\":\"you\",\"list\":[1,2,3]}");
    try testing.expect(!result.is_error);
    try testing.expectEqualStrings("hello you 3", result.text);
    try testing.expectEqualStrings("hello you 3", result.expanded[0].text);
    // A tool that returns nothing gives an empty text.
    try testing.expectEqualStrings("", t.call("quiet", "{}").text);
    try testing.expectEqual(0, c.lua_gettop(t.host.vm.state));
}

test "execute returns nil with message/details on soft failure and forwards ctx.tools" {
    var t: TestHost = undefined;
    try t.init(.{});
    defer t.deinit();
    try t.loadClean(
        \\jig.tool { name = "refuse", execute = function() return nil, "no todo 9", { id = 9 } end }
        \\jig.tool { name = "pass", execute = function(ctx, args) return ctx.tools.read.execute({ path = "missing.txt" }) end }
    );
    const refused = t.call("refuse", "{}");
    try testing.expect(refused.is_error);
    try testing.expectEqualStrings("no todo 9", refused.text);
    try testing.expectEqualStrings("{\"id\":9}", refused.details_json);

    const passed = t.call("pass", "{}");
    try testing.expect(passed.is_error);
    try testing.expect(std.mem.find(u8, passed.text, "missing.txt") != null);
    try testing.expect(std.mem.find(u8, passed.text, "traceback") == null);
}

test "execute error returns traceback and leaves VM usable" {
    var t: TestHost = undefined;
    try t.init(.{});
    defer t.deinit();
    try t.loadClean(
        \\local count = 0
        \\jig.tool { name = "flaky", execute = function(_, args)
        \\  count = count + 1
        \\  if args.fail then error("it broke") end
        \\  return "call " .. count
        \\end }
    );
    const failed = t.call("flaky", "{\"fail\":true}");
    try testing.expect(failed.is_error);
    try testing.expectStringStartsWith(failed.text, "init.lua:4: it broke\nstack traceback:");
    // A UI shows the whole error once the call is open.
    try testing.expectEqualStrings(failed.text, failed.expanded[0].text);
    try testing.expectEqualStrings("call 2", t.call("flaky", "{}").text);
    try testing.expect(t.call("flaky", "not json").is_error);
    try testing.expectEqualStrings("call 3", t.call("flaky", "{}").text);
    try testing.expectEqual(0, c.lua_gettop(t.host.vm.state));
}

test "init file error reports notice while keeping earlier registrations" {
    var t: TestHost = undefined;
    try t.init(.{});
    defer t.deinit();
    try t.load(
        \\jig.tool { name = "first", execute = function() return "one" end }
        \\error("stop here")
        \\jig.tool { name = "never", execute = function() return "no" end }
    );
    try testing.expectEqualStrings("init.lua:2: stop here", t.lastNotice());
    try t.host.loadSource("jig.tool { name = 'second' execute = }", "@other.lua");
    try testing.expectStringStartsWith(t.lastNotice(), "other.lua:1:");
    try t.host.loadSource("jig.tool { name = 'third', execute = function() return 'three' end }", "@third.lua");

    try testing.expectEqual(2, t.host.notices.items.len);
    try testing.expectEqualStrings("one", t.call("first", "{}").text);
    try testing.expectEqualStrings("three", t.call("third", "{}").text);
    try testing.expect(t.call("never", "{}").is_error);
    try testing.expect(t.call("second", "{}").is_error);
}

test "a wrong argument to a jig function is an error that names the function and the field" {
    var t: TestHost = undefined;
    try t.init(.{});
    defer t.deinit();
    const cases = [_][2][]const u8{
        .{ "jig.tool { execute = function() end }", "init.lua:1: jig.tool: name must be a string" },
        .{ "jig.tool { name = 'x' }", "init.lua:1: jig.tool: execute must be a function" },
        .{ "jig.tool { name = 'x', execute = function() end, parameters = { f = print } }", "init.lua:1: jig.tool: a function, a thread or a userdata has no JSON form" },
        .{ "jig.json.decode('{')", "init.lua:1: jig.json.decode: the text is not JSON" },
    };
    for (cases) |case| {
        try t.load(case[0]);
        try testing.expectEqualStrings(case[1], t.lastNotice());
    }
    try t.load("jig.on('nope', function() end)");
    try testing.expect(std.mem.find(u8, t.lastNotice(), "invalid option 'nope'") != null);
    try testing.expectEqual(5, t.builder.registry().tools.len);
}

test "interrupted Lua tool stops promptly and leaves VM usable" {
    var t: TestHost = undefined;
    try t.init(.{});
    defer t.deinit();
    try t.loadClean(
        \\jig.tool { name = "spin", execute = function(_, args)
        \\  while args.forever do end
        \\  return "done"
        \\end }
    );
    const Setter = struct {
        fn run(flag: *Abort) void {
            Io.sleep(testing.io, .fromMilliseconds(50), .awake) catch {};
            flag.set(testing.io);
        }
    };
    var setter = try testing.io.concurrent(Setter.run, .{&t.dir.abort});
    const started = Io.Timestamp.now(testing.io, .awake);
    const result = t.call("spin", "{\"forever\":true}");
    setter.await(testing.io);
    try testing.expect(result.is_error);
    try testing.expectStringStartsWith(result.text, "interrupted");
    try testing.expect(started.untilNow(testing.io, .awake).nanoseconds < 5 * std.time.ns_per_s);

    t.dir.abort.reset();
    try testing.expectEqualStrings("done", t.call("spin", "{}").text);
}

test "Lua tool exceeding memory limit fails cleanly and leaves VM usable" {
    var t: TestHost = undefined;
    try t.init(.{ .memory_limit = 512 * 1024 });
    defer t.deinit();
    try t.loadClean(
        \\jig.tool { name = "hoard", execute = function(_, args)
        \\  local kept = {}
        \\  for i = 1, args.count do kept[i] = string.rep("x", 1000) .. i end
        \\  return "kept " .. #kept
        \\end }
    );
    const result = t.call("hoard", "{\"count\":100000000}");
    try testing.expect(result.is_error);
    try testing.expect(std.mem.find(u8, result.text, "not enough memory") != null);
    try testing.expectEqualStrings("kept 10", t.call("hoard", "{\"count\":10}").text);
}

test "jig.json round-trips Lua values and JSON text" {
    var t: TestHost = undefined;
    try t.init(.{});
    defer t.deinit();
    try t.loadClean(
        \\local json = jig.json
        \\assert(json.encode({}) == "{}")
        \\assert(json.encode(json.array()) == "[]")
        \\assert(json.encode(json.array({})) == "[]")
        \\assert(json.encode({ 1, "a", false }) == '[1,"a",false]')
        \\assert(json.encode({ a = { 1.5 } }) == '{"a":[1.5]}')
        \\assert(json.encode("x") == '"x"')
        \\assert(json.encode({ json.null }) == "[null]")
        \\for _, text in ipairs({ "{}", "[]", '[1,"a",false,null]', '{"a":[]}', '{"a":{"b":[{}]}}', "3", '"s"', "true", "null" }) do
        \\  assert(json.encode(json.decode(text)) == text, text)
        \\end
        \\local value = json.decode('{"list":[1,null,3],"gone":null}')
        \\assert(#value.list == 3 and value.list[2] == json.null and value.gone == nil)
        \\assert(not pcall(json.encode, { [1.5] = "x" }))
    );
}

fn talkTool(_: *const tools.Tool, ctx: tools.Context, arena: Allocator, _: []const u8) tools.Result {
    ctx.show("part\n");
    return tools.plainResult(arena, "said", false);
}

const Shown = struct {
    gpa: Allocator,
    calls: std.ArrayList(u8) = .empty,

    fn output(self: *Shown) tools.Output {
        return .{ .ctx = self, .send = send };
    }

    fn send(ctx: *anyopaque, call_id: []const u8, text: []const u8) void {
        const self: *Shown = @ptrCast(@alignCast(ctx));
        self.calls.print(self.gpa, "{s}: {s}", .{ call_id, text }) catch {};
    }
};

test "the output of a tool that a Lua tool runs shows in the call of the Lua tool" {
    var t: TestHost = undefined;
    try t.init(.{});
    defer t.deinit();
    try t.builder.register(.{ .name = "talk", .description = "", .parameters_json = "{}", .execute = talkTool });
    try t.loadClean(
        \\jig.tool { name = "outer", execute = function(ctx) return ctx.tools.talk.execute({}) end }
    );
    var shown: Shown = .{ .gpa = t.dir.arena() };
    t.made = t.builder.registry();
    var ctx = t.dir.context();
    ctx.tools = .{ .registry = &t.made };
    ctx.output = shown.output();
    ctx.call_id = "call-outer";
    const result = t.made.call(ctx, t.dir.arena(), "outer", "{}");
    try testing.expectEqualStrings("said", result.text);
    try testing.expectEqualStrings("call-outer: part\n", shown.calls.items);
}

test "replacement Lua tool inherits renderers from replaced tool" {
    var t: TestHost = undefined;
    try t.init(.{});
    defer t.deinit();
    const path = try t.dir.write("a.txt", "hello\n");
    try t.loadClean(
        \\jig.tool { name = "read", execute = function(ctx, args)
        \\  local text, err, details = ctx.tools.read.execute(args)
        \\  return text and text:upper(), err, details
        \\end }
        \\jig.tool { name = "loud", execute = function(ctx, args) return ctx.tools.read.execute(args) end }
        \\assert(jig.tools.read.renderresult == nil and jig.tools.read.rendercall == nil)
    );
    const arena = t.dir.arena();
    const args = try arena.print("{{\"path\":\"{s}\"}}", .{path});
    const replaced = t.call("read", args);
    try testing.expectEqualStrings("1 line", try tools.content.plain(arena, replaced.summary));
    try testing.expectEqualStrings("1│ HELLO\n", replaced.text);
    // The view shows the lines of the file, from the data of the read.
    try testing.expectEqualStrings("1  hello\n", try tools.content.plain(arena, replaced.expanded));
    const made = t.builder.registry();
    const call = (try made.renderCall(arena, .{ .cwd = t.dir.root }, "read", args)).?;
    try testing.expectEqualStrings("a.txt", try tools.content.plain(arena, call.summary));
    try testing.expectEqual(@as(usize, 0), t.call("loud", args).summary.len);
}

test "a Lua tool that returns what ctx.tools gave passes on its images" {
    var t: TestHost = undefined;
    try t.init(.{});
    defer t.deinit();
    const image = try t.dir.write("a.png", "\x89PNG\r\n\x1a\n");
    try t.loadClean(
        \\jig.tool { name = "look", execute = function(ctx, args) return ctx.tools.read.execute(args) end }
    );
    const shot = t.call("look", try t.dir.arena().print("{{\"path\":\"{s}\"}}", .{image}));
    try testing.expectEqual(@as(usize, 1), shot.images.len);
}

test "ctx.tools exposes tool renderers as functions returning spans" {
    var t: TestHost = undefined;
    try t.init(.{});
    defer t.deinit();
    const path = try t.dir.write("a.txt", "hello\n");
    try t.loadClean(
        \\jig.tool {
        \\  name = "look",
        \\  execute = function(ctx, args) return ctx.tools.read.execute(args) end,
        \\  rendercall = function(ctx, args)
        \\    local summary, expanded = ctx.tools.read.rendercall(args)
        \\    table.insert(summary, 1, "look ")
        \\    return summary, expanded
        \\  end,
        \\  renderresult = function(ctx, result)
        \\    local summary, expanded = ctx.tools.read.renderresult(result)
        \\    table.insert(summary, { " via look", { role = "accent" } })
        \\    return summary, expanded
        \\  end,
        \\}
    );
    const arena = t.dir.arena();
    const args = try arena.print("{{\"path\":\"{s}\"}}", .{path});
    const result = t.call("look", args);
    try testing.expectEqualStrings("1 line via look", try tools.content.plain(arena, result.summary));
    try testing.expectEqual(tools.content.Role.muted, result.summary[0].style.role);
    try testing.expectEqual(tools.content.Role.accent, result.summary[1].style.role);
    try testing.expectEqualStrings("1  hello\n", try tools.content.plain(arena, result.expanded));
    try testing.expect(result.expanded[0].style.gutter);
    const made = t.builder.registry();
    const call = (try made.renderCall(arena, .{ .cwd = t.dir.root }, "look", args)).?;
    try testing.expectEqualStrings("look a.txt", try tools.content.plain(arena, call.summary));
    try testing.expectEqual(0, t.host.notices.items.len);
}

test "ctx.tools own name renders as replaced tool and defaults to raw without renderers" {
    var t: TestHost = undefined;
    try t.init(.{});
    defer t.deinit();
    const path = try t.dir.write("a.txt", "hello\n");
    try t.loadClean(
        \\local function join(...)
        \\  local spans = {}
        \\  for _, part in ipairs({ ... }) do
        \\    for _, span in ipairs(type(part) == "string" and { part } or part) do table.insert(spans, span) end
        \\  end
        \\  return spans
        \\end
        \\jig.tool { name = "plain", execute = function() return "text" end }
        \\jig.tool {
        \\  name = "read",
        \\  execute = function(ctx, args) return ctx.tools.read.execute(args) end,
        \\  rendercall = function(ctx, args)
        \\    local summary, open = ctx.tools.read.rendercall(args)
        \\    assert(open == nil, "an open read shows nothing more")
        \\    return join(summary, " ", ctx.tools.plain.rendercall({ a = 1 }))
        \\  end,
        \\}
        \\-- A second replacement renders through the first.
        \\jig.tool {
        \\  name = "read",
        \\  execute = function(ctx, args) return ctx.tools.read.execute(args) end,
        \\  rendercall = function(ctx, args) return join("[", ctx.tools.read.rendercall(args), "]") end,
        \\  renderresult = function(ctx, result)
        \\    local _, text = ctx.tools.plain.renderresult({ text = "raw" })
        \\    return join(ctx.tools.read.renderresult(result), " ", text)
        \\  end,
        \\}
    );
    const arena = t.dir.arena();
    const args = try arena.print("{{\"path\":\"{s}\"}}", .{path});
    const made = t.builder.registry();
    const call = (try made.renderCall(arena, .{ .cwd = t.dir.root }, "read", args)).?;
    try testing.expectEqualStrings("[a.txt {\"a\":1}]", try tools.content.plain(arena, call.summary));
    try testing.expectEqualStrings("1 line raw", try tools.content.plain(arena, t.call("read", args).summary));
    try testing.expectEqual(0, t.host.notices.items.len);
}

test "ctx.tools in a render function blocks execute and filters to allowed tools" {
    var t: TestHost = undefined;
    try t.init(.{});
    defer t.deinit();
    const Native = struct {
        fn allows(_: ?*const anyopaque, name: []const u8) bool {
            return !std.mem.eql(u8, name, "edit");
        }
    };
    try t.loadClean(
        \\jig.tool {
        \\  name = "masked",
        \\  execute = function() return "ok" end,
        \\  rendercall = function(ctx) return tostring(ctx.tools.read ~= nil and ctx.tools.edit == nil) end,
        \\}
        \\jig.tool { name = "runs", execute = function() return "ok" end, rendercall = function(ctx) ctx.tools.read.execute({}) end }
        \\jig.tool { name = "late", execute = function() return "ok" end, renderresult = function(ctx) ctx.tools.read.execute({}) end }
    );
    const arena = t.dir.arena();
    const made = t.builder.registry();
    const masked = (try made.renderCall(arena, .{ .tools = .{ .registry = &made, .allows = Native.allows } }, "masked", "{}")).?;
    try testing.expectEqualStrings("true", try tools.content.plain(arena, masked.summary));

    _ = try made.renderCall(arena, .{}, "runs", "{}");
    try testing.expectStringEndsWith(t.lastNotice(), "ctx.tools.read.execute works only in execute, not in rendercall");
    _ = t.call("late", "{}");
    try testing.expectStringEndsWith(t.lastNotice(), "ctx.tools.read.execute works only in execute, not in renderresult");
}

test "replacement Lua tool runs in place of read and calls original via ctx.tools" {
    var t: TestHost = undefined;
    try t.init(.{});
    defer t.deinit();
    const path = try t.dir.write("a.txt", "hello\n");
    try t.loadClean(
        \\reads = 0
        \\jig.on("tool_call", function(_, call) if call.name == "read" then reads = reads + 1 end end)
        \\jig.tool { name = "read", description = "Reads, loudly.", execute = function(ctx, args)
        \\  local text, err = ctx.tools.read.execute(args)
        \\  if not text then return "could not read: " .. err end
        \\  return text:upper()
        \\end }
        \\-- A second replacement runs the first one.
        \\jig.tool { name = "read", execute = function(ctx, args)
        \\  return "[" .. ctx.tools.read.execute(args) .. "]"
        \\end }
    );
    const made = t.builder.registry();
    try testing.expectEqual(5, made.tools.len);
    try testing.expectEqualStrings("read", made.definitions[0].name);

    const result = t.call("read", try t.dir.arena().print("{{\"path\":\"{s}\"}}", .{path}));
    try testing.expect(!result.is_error);
    try testing.expectStringStartsWith(result.text, "[");
    try testing.expect(std.mem.find(u8, result.text, "HELLO") != null);
    try t.host.vm.run("assert(reads == 1, reads)", "=test");

    // The replaced tool fails for arguments without a path, and the call does not raise.
    const failed = t.call("read", "{}");
    try testing.expect(!failed.is_error);
    try testing.expectStringStartsWith(failed.text, "[could not read: invalid arguments for read");
    try testing.expectEqual(0, c.lua_gettop(t.host.vm.state));
}

test "ctx.tools runs allowed tools through hooks without UI output" {
    var t: TestHost = undefined;
    try t.init(.{});
    defer t.deinit();
    const path = try t.dir.write("a.txt", "hello\n");
    const Native = struct {
        fn seen(_: *const tools.Tool, ctx: tools.Context, arena: Allocator, args_json: []const u8) tools.Result {
            return tools.plainResult(arena, arena.print("{s} {s}", .{ if (ctx.hidden) "hidden" else "shown", args_json }) catch "", false);
        }
        fn allows(_: ?*const anyopaque, name: []const u8) bool {
            return !std.mem.eql(u8, name, "edit");
        }
    };
    try t.builder.register(.{ .name = "seen", .description = "", .parameters_json = "{}", .execute = Native.seen });
    try t.loadClean(
        \\jig.on("tool_call", function(_, call) if call.name == "write" then return "no writing" end end)
        \\jig.tool { name = "probe", execute = function(ctx, args)
        \\  local text, err, details = ctx.tools.read.execute({ path = args.path })
        \\  assert(text:find("hello") and err == nil and details.content:find("hello"), err)
        \\  local failed, message, none = ctx.tools.read.execute({})
        \\  assert(failed == nil and message:find("invalid arguments for read") and none == nil, message)
        \\  local blocked, why = ctx.tools.write.execute({ path = args.path, content = "" })
        \\  assert(blocked == nil and why == "no writing", why)
        \\  assert(ctx.tools.seen.execute() == "hidden {}", ctx.tools.seen.execute())
        \\  assert(ctx.tools.probe == nil and ctx.tools.nope == nil and ctx.tools.edit == nil)
        \\  local ok, message = pcall(function() return ctx.tools.edit.execute({}) end)
        \\  assert(not ok and message:find("edit"), message)
        \\  return "ok"
        \\end }
    );
    const made = t.builder.registry();
    var known: tools.Known = .init(testing.allocator, t.dir.root);
    defer known.deinit();
    var ctx = t.dir.context();
    ctx.tools = .{ .registry = &made, .allows = Native.allows };
    ctx.known = &known;
    const result = made.call(ctx, t.dir.arena(), "probe", try t.dir.arena().print("{{\"path\":\"{s}\"}}", .{path}));
    try testing.expectEqualStrings("ok", result.text);
    try testing.expectEqualStrings("hello\n", try t.dir.read("a.txt"));
    _ = try t.dir.write("a.txt", "hello again\n");
    try testing.expectEqualStrings("[1 file you read changed since you read it: a.txt. Read it again before you edit it.]", (try known.check(testing.io, t.dir.arena())) orelse "");
}

test "ctx.activity updates run activity text and is a no-op outside runs" {
    var t: TestHost = undefined;
    try t.init(.{});
    defer t.deinit();
    const Recorder = struct {
        text: []const u8 = "",

        const Self = @This();

        fn set(ctx: *anyopaque, text: []const u8) void {
            const self: *Self = @ptrCast(@alignCast(ctx));
            self.text = testing.allocator.dupe(u8, text) catch "";
        }
    };
    try t.loadClean(
        \\jig.tool { name = "busy", execute = function(ctx) ctx.activity("Reading tests") return "ok" end }
    );
    const made = t.builder.registry();
    var recorder: Recorder = .{};
    defer testing.allocator.free(recorder.text);
    var ctx = t.dir.context();
    ctx.activity = .{ .ctx = &recorder, .set = Recorder.set };
    try testing.expectEqualStrings("ok", made.call(ctx, t.dir.arena(), "busy", "{}").text);
    try testing.expectEqualStrings("Reading tests", recorder.text);

    try testing.expectEqualStrings("ok", t.call("busy", "{}").text);
}

test "jig.tools returns a fresh schema copy on each access" {
    var t: TestHost = undefined;
    try t.init(.{});
    defer t.deinit();
    try t.loadClean(
        \\assert(jig.tools.nope == nil)
        \\local bash = jig.tools.bash
        \\assert(bash.name == "bash" and bash.description:find("bash") and bash.prompt[1]:find("bash"))
        \\assert(jig.tools.bash.prompt ~= jig.tools.bash.prompt)
        \\assert(bash.parameters.properties.command.type == "string")
        \\assert(jig.tools.bash.parameters ~= jig.tools.bash.parameters)
        \\local parameters = bash.parameters
        \\parameters.properties.reason = { type = "string" }
        \\assert(jig.tools.bash.parameters.properties.reason == nil)
        \\assert(bash.actions[1].name == "stop" and bash.actions[2].label == "run in background")
        \\assert(bash.read_only == false and next(bash.annotations) == nil)
        \\assert(jig.tools.read.read_only == true and jig.tools.read.annotations.read_only == true)
        \\assert(jig.tools.read.annotations ~= jig.tools.read.annotations)
        \\jig.tool { name = "lookup", read_only = true, execute = function() return "ok" end }
        \\assert(jig.tools.lookup.read_only == true and jig.tools.lookup.annotations.read_only == true)
        \\jig.tool { name = "plain", execute = function() return "ok" end }
        \\assert(jig.tools.plain.read_only == false and next(jig.tools.plain.annotations) == nil)
        \\jig.tool { name = "bash", description = bash.description, prompt = bash.prompt, parameters = parameters, actions = bash.actions,
        \\  execute = function(ctx, args)
        \\    args.reason = nil
        \\    return ctx.tools.bash.execute(args)
        \\  end }
        \\assert(jig.tools.bash.parameters.properties.reason.type == "string")
    );
    const ran = t.call("bash", try t.dir.arena().print("{{\"command\":\"echo hi\",\"timeout\":5,\"cwd\":\"{s}\",\"reason\":\"greet\"}}", .{t.dir.root}));
    try testing.expect(!ran.is_error);
    try testing.expect(std.mem.find(u8, ran.text, "hi") != null);
    try testing.expect(std.mem.find(u8, ran.details_json, "\"code\":0") != null);
    try testing.expect(t.call("bash", "{\"command\":5}").is_error);
    const offered = t.builder.registry().find("bash").?.actions;
    try testing.expectEqual(2, offered.len);
    try testing.expectEqualStrings("background", offered[1].name);
    try testing.expectEqualStrings("run in background", offered[1].label);

    try t.load("jig.tool { name = \"bad\", actions = { \"stop\" }, execute = function() return \"\" end }");
    try testing.expectEqualStrings("init.lua:1: jig.tool: actions must be a list of { name, label }", t.lastNotice());

    try t.load("jig.tool { name = \"bad\", read_only = \"yes\", execute = function() return \"\" end }");
    try testing.expectEqualStrings("init.lua:1: jig.tool: read_only must be a boolean", t.lastNotice());

    try t.builder.register(.{
        .name = "mcp__search",
        .description = "Searches.",
        .parameters_json = "{}",
        .annotations = .{
            .title = "Search",
            .read_only = true,
            .destructive = false,
            .idempotent = true,
            .open_world = false,
        },
        .execute = noopTool,
    });
    try t.loadClean(
        \\local info = jig.tools.mcp__search
        \\assert(info.read_only == true)
        \\assert(info.annotations.title == "Search")
        \\assert(info.annotations.read_only == true)
        \\assert(info.annotations.destructive == false)
        \\assert(info.annotations.idempotent == true)
        \\assert(info.annotations.open_world == false)
    );
}

fn noopTool(_: *const tools.Tool, _: tools.Context, arena: Allocator, _: []const u8) tools.Result {
    return tools.plainResult(arena, "", false);
}

test "rendercall and renderresult customize collapsed, open, nil and default tool display" {
    var t: TestHost = undefined;
    try t.init(.{});
    defer t.deinit();
    try t.loadClean(
        \\jig.tool {
        \\  name = "fetch",
        \\  execute = function(_, args) return "line 1\nline 2", nil, { lines = 2 } end,
        \\  rendercall = function(ctx, args) return args.url .. " from " .. ctx.cwd end,
        \\  renderresult = function(_, result) return result.details.lines .. " lines", "all: " .. result.text end,
        \\}
        \\jig.tool { name = "plain", execute = function() return "a\nb" end }
        \\jig.tool { name = "both", execute = function() return "" end, rendercall = function(_, args) return "a query", "SELECT " .. args.q end }
        \\jig.tool { name = "short", execute = function() return "x" end, renderresult = function(_, result) return result.details == nil and "1 line" end }
        \\jig.tool { name = "quiet", execute = function() return "y" end, rendercall = function() end, renderresult = function() end }
    );
    const made = t.builder.registry();
    const arena = t.dir.arena();
    const shown = (try made.renderCall(arena, .{ .cwd = "/work" }, "fetch", "{\"url\":\"https://example.com\"}")).?;
    try testing.expectEqualStrings("https://example.com from /work", shown.summary[0].text);
    try testing.expectEqual(@as(usize, 0), shown.expanded.len);
    try testing.expectEqualStrings("{}", (try made.renderCall(arena, .{}, "plain", "{}")).?.summary[0].text);
    const both = (try made.renderCall(arena, .{}, "both", "{\"q\":\"1\"}")).?;
    try testing.expectEqualStrings("a query", both.summary[0].text);
    try testing.expectEqualStrings("SELECT 1", both.expanded[0].text);
    try testing.expectEqual(null, try made.renderCall(arena, .{}, "quiet", "{}"));

    const result = t.call("fetch", "{}");
    try testing.expectEqualStrings("line 1\nline 2", result.text);
    try testing.expectEqualStrings("2 lines", result.summary[0].text);
    try testing.expectEqual(tools.content.Role.muted, result.summary[0].style.role);
    try testing.expectEqualStrings("all: line 1\nline 2", result.expanded[0].text);
    try testing.expectEqualStrings("{\"lines\":2}", result.details_json);
    const plain = t.call("plain", "{}");
    try testing.expectEqualStrings("", plain.details_json);
    try testing.expectEqual(0, plain.summary.len);
    try testing.expectEqualStrings("a\nb", plain.expanded[0].text);
    const short = t.call("short", "{}");
    try testing.expectEqualStrings("1 line", short.summary[0].text);
    try testing.expectEqual(0, short.expanded.len);
    const quiet = t.call("quiet", "{}");
    try testing.expectEqualStrings("y", quiet.text);
    try testing.expectEqual(0, quiet.summary.len);
    try testing.expectEqual(0, quiet.expanded.len);
    try testing.expectEqual(0, t.host.notices.items.len);
}

test "a render function that fails shows as a tool without one, with a notice" {
    var t: TestHost = undefined;
    try t.init(.{});
    defer t.deinit();
    try t.loadClean(
        \\jig.tool { name = "broken", execute = function() return "ok" end, rendercall = function() error("no call") end, renderresult = function() error("no result") end }
        \\jig.tool { name = "odd", execute = function() return "ok" end, rendercall = function() return true end, renderresult = function() return "fine", true end }
    );
    const made = t.builder.registry();
    const arena = t.dir.arena();
    try testing.expectEqualStrings("{\"a\":1}", (try made.renderCall(arena, .{}, "broken", "{\"a\":1}")).?.summary[0].text);
    try testing.expectStringStartsWith(t.lastNotice(), "the tool broken failed in rendercall: ");
    try testing.expectStringEndsWith(t.lastNotice(), "no call");
    const broken = t.call("broken", "{}");
    try testing.expect(!broken.is_error);
    try testing.expectEqual(0, broken.summary.len);
    try testing.expectEqualStrings("ok", broken.expanded[0].text);
    try testing.expectStringStartsWith(t.lastNotice(), "the tool broken failed in renderresult: ");
    try testing.expectStringEndsWith(t.lastNotice(), "no result");

    try testing.expectEqualStrings("{}", (try made.renderCall(arena, .{}, "odd", "{}")).?.summary[0].text);
    try testing.expectStringStartsWith(t.lastNotice(), "the tool odd failed in rendercall: ");
    try testing.expectEqualStrings("ok", t.call("odd", "{}").expanded[0].text);
    try testing.expectStringStartsWith(t.lastNotice(), "the tool odd failed in renderresult: ");
    try testing.expectEqual(4, t.host.notices.items.len);

    try t.loadClean(
        \\jig.tool {
        \\  name = "endless",
        \\  execute = function() return "ok" end,
        \\  renderresult = function() while true do end end,
        \\}
    );
    t.host.abort = &t.dir.abort;
    const Late = struct {
        fn abort(target: *Abort) void {
            testing.io.sleep(.fromSeconds(5), .awake) catch return;
            target.set(testing.io);
        }
    };
    var late = try testing.io.concurrent(Late.abort, .{&t.dir.abort});
    defer late.cancel(testing.io);
    const endless = t.call("endless", "{}");
    try testing.expect(!endless.is_error);
    try testing.expectEqualStrings("ok", endless.expanded[0].text);
    try testing.expectStringEndsWith(t.lastNotice(), "timed out");
}

test "rendercall runs while a Lua tool waits in a call of ctx.tools" {
    var t: TestHost = undefined;
    try t.init(.{});
    defer t.deinit();
    const Inner = struct {
        var made: registry.Registry = undefined;
        fn execute(_: *const tools.Tool, _: tools.Context, arena: Allocator, _: []const u8) tools.Result {
            const shown = (made.renderCall(arena, .{}, "inner", "{}") catch null) orelse return tools.plainResult(arena, "nothing", true);
            return tools.plainResult(arena, shown.summary[0].text, false);
        }
    };
    try t.builder.register(.{ .name = "inner", .description = "", .parameters_json = "{}", .execute = Inner.execute });
    try t.loadClean(
        \\jig.tool { name = "inner", execute = function(ctx, args) return "[" .. ctx.tools.inner.execute(args) .. "]" end, rendercall = function() return "inner call" end }
    );
    Inner.made = t.builder.registry();
    try testing.expectEqualStrings("[inner call]", t.call("inner", "{}").text);
}

test "a render task that is canceled stays canceled" {
    var t: TestHost = undefined;
    try t.init(.{});
    defer t.deinit();
    try t.loadClean(
        \\jig.tool { name = "shown", execute = function() return "" end, rendercall = function() return "shown" end }
    );
    const made = t.builder.registry();
    const Rendering = struct {
        fn run(from: *const registry.Registry) Io.Cancelable!void {
            var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena_state.deinit();
            _ = from.renderCall(arena_state.allocator(), .{}, "shown", "{}") catch {};
            try Io.sleep(testing.io, .fromSeconds(5), .awake);
        }
    };
    var task = try testing.io.concurrent(Rendering.run, .{&made});
    try testing.expectError(error.Canceled, task.cancel(testing.io));
}

test "a Lua tool runs while another waits in a call of ctx.tools, from the task that waits or another" {
    var t: TestHost = undefined;
    try t.init(.{});
    defer t.deinit();
    const Native = struct {
        var made: registry.Registry = undefined;
        fn outer(_: *const tools.Tool, ctx: tools.Context, arena: Allocator, _: []const u8) tools.Result {
            const here = made.call(ctx, arena, "leaf", "{}");
            var task = ctx.io.concurrent(elsewhere, .{ctx}) catch return tools.plainResult(arena, "no task", true);
            const there = task.await(ctx.io);
            return tools.plainResult(arena, arena.print("{s}, {s}", .{ here.text, there }) catch "", false);
        }
        fn elsewhere(ctx: tools.Context) []const u8 {
            var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena_state.deinit();
            const text = made.call(ctx, arena_state.allocator(), "leaf", "{}").text;
            return if (std.mem.eql(u8, text, "leaf done")) "leaf done" else "failed";
        }
        fn leaf(_: *const tools.Tool, _: tools.Context, arena: Allocator, _: []const u8) tools.Result {
            return tools.plainResult(arena, "done", false);
        }
    };
    try t.builder.register(.{ .name = "outer", .description = "", .parameters_json = "{}", .execute = Native.outer });
    try t.builder.register(.{ .name = "leaf", .description = "", .parameters_json = "{}", .execute = Native.leaf });
    try t.loadClean(
        \\jig.tool { name = "outer", execute = function(ctx, args) return ctx.tools.outer.execute(args) end }
        \\jig.tool { name = "leaf", execute = function(ctx, args) return "leaf " .. ctx.tools.leaf.execute(args) end }
    );
    Native.made = t.builder.registry();
    try testing.expectEqualStrings("leaf done, leaf done", t.call("outer", "{}").text);
}

test "a footer in an endless loop fails at its deadline, and a Lua tool runs after it" {
    var t: TestHost = undefined;
    try t.init(.{});
    defer t.deinit();
    try t.loadClean(
        \\function jig.ui.footer() while true do end end
        \\jig.tool { name = "after", execute = function() return "ran" end }
    );
    try testing.expectEqual(null, t.host.footer(t.dir.arena(), .{ .model = "m", .cwd = "/work" }));
    try testing.expect(std.mem.find(u8, t.lastNotice(), "timed out") != null);
    try testing.expectEqualStrings("ran", t.call("after", "{}").text);
}

test "a Lua tool that waits in a call of ctx.tools and a Lua request that comes meanwhile both finish" {
    var t: TestHost = undefined;
    try t.init(.{});
    defer t.deinit();
    const Gate = struct {
        var started: Io.Event = .unset;
        var open: Io.Event = .unset;

        fn execute(_: *const tools.Tool, ctx: tools.Context, arena: Allocator, _: []const u8) tools.Result {
            started.set(ctx.io);
            open.waitUncancelable(ctx.io);
            return tools.plainResult(arena, "read", false);
        }
    };
    Gate.started = .unset;
    Gate.open = .unset;
    try t.builder.register(.{ .name = "read", .description = "", .parameters_json = "{}", .execute = Gate.execute });
    try t.loadClean(
        \\jig.tool { name = "outer", execute = function(ctx) return "[" .. ctx.tools.read.execute({}) .. "]" end }
        \\function jig.ui.footer() return { { "meanwhile" } } end
    );
    var outer = try testing.io.concurrent(TestHost.call, .{ &t, "outer", "{}" });
    Gate.started.waitUncancelable(testing.io);

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const rows = t.host.footer(arena_state.allocator(), .{ .model = "m", .cwd = "/work" }).?.content;
    try testing.expectEqualStrings("meanwhile", rows[0][0][0].text);

    Gate.open.set(testing.io);
    try testing.expectEqualStrings("[read]", outer.await(testing.io).text);
}

test "Lua tool hook runs while another Lua tool waits in ctx.tools" {
    var t: TestHost = undefined;
    try t.init(.{});
    defer t.deinit();
    const Native = struct {
        var made: registry.Registry = undefined;
        var task: Io.Future(void) = undefined;
        var done: std.atomic.Value(bool) = .init(false);
        fn outer(_: *const tools.Tool, ctx: tools.Context, arena: Allocator, _: []const u8) tools.Result {
            task = ctx.io.concurrent(elsewhere, .{ctx}) catch return tools.plainResult(arena, "no task", true);
            var waited: usize = 0;
            while (!done.load(.acquire)) : (waited += 1) {
                if (waited == 2000) return tools.plainResult(arena, "the hook of another task waits", true);
                Io.sleep(ctx.io, .fromMilliseconds(1), .awake) catch {};
            }
            return made.call(ctx, arena, "leaf", "{}");
        }
        fn elsewhere(ctx: tools.Context) void {
            var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena_state.deinit();
            if (std.mem.eql(u8, made.call(ctx, arena_state.allocator(), "leaf", "{}").text, "LEAF")) done.store(true, .release);
        }
    };
    try t.builder.register(.{ .name = "outer", .description = "", .parameters_json = "{}", .execute = Native.outer });
    try t.loadClean(
        \\jig.on("tool_result", function(_, event) if event.call.name == "leaf" then event.text = event.text:upper() end end)
        \\jig.tool { name = "outer", execute = function(ctx, args) return ctx.tools.outer.execute(args) end }
        \\jig.tool { name = "leaf", execute = function() return "leaf" end }
    );
    Native.made = t.builder.registry();
    const result = t.call("outer", "{}");
    Native.task.await(testing.io);
    try testing.expectEqualStrings("LEAF", result.text);
}

const Notices = struct {
    lines: std.ArrayList(Notice) = .empty,

    fn sink(self: *Notices) tools.Notify {
        return .{ .ctx = self, .send = send };
    }

    fn send(ctx: *anyopaque, level: tools.Notify.Level, text: []const u8) void {
        const self: *Notices = @ptrCast(@alignCast(ctx));
        self.lines.append(testing.allocator, .{ .level = level, .text = testing.allocator.dupe(u8, text) catch return }) catch return;
    }

    fn deinit(self: *Notices) void {
        for (self.lines.items) |line| testing.allocator.free(line.text);
        self.lines.deinit(testing.allocator);
        self.* = undefined;
    }
};

test "Lua hooks handle request, tool_call, tool_result and run_end events" {
    var t: TestHost = undefined;
    try t.init(.{});
    defer t.deinit();
    try t.loadClean(
        \\ended = 0
        \\jig.on("before_request", function(_, event)
        \\  assert(event.messages == nil)
        \\  table.insert(event.prompt.jig, "Be kind.")
        \\end)
        \\jig.on("before_request", function(_, event) table.insert(event.prompt.jig, "Twice.") end)
        \\jig.on("tool_call", function(_, event)
        \\  if event.name == "bash" and event.args.command:find("rm ") then return "no rm here" end
        \\end)
        \\jig.on("tool_result", function(_, event)
        \\  if event.call.name == "shout" then event.text = event.text:upper() end
        \\  if event.call.name == "nope" then event.text, event.is_error = "handled", false end
        \\  return "a return value changes nothing"
        \\end)
        \\jig.on("run_end", function(_, event) assert(next(event) == nil) ended = ended + 1 end)
        \\jig.tool { name = "shout", execute = function(_, args) return args.text end }
        \\jig.tool { name = "ended", execute = function() return tostring(ended) end }
    );
    const made = t.builder.registry();
    const arena = t.dir.arena();

    try testing.expectEqualStrings("<section name=\"jig\">\nYou help.\nBe kind.\nTwice.\n\n# context\n\nNotes.\n</section>", try renderRequest(made, arena, null));

    const blocked = t.call("bash", "{\"command\":\"rm -r x\",\"cwd\":\".\",\"timeout\":5}");
    try testing.expect(blocked.is_error);
    try testing.expectEqualStrings("no rm here", blocked.text);

    const loud = t.call("shout", "{\"text\":\"hi\"}");
    try testing.expectEqualStrings("HI", loud.text);
    try testing.expectEqualStrings("HI", loud.expanded[0].text);
    const handled = t.call("nope", "{}");
    try testing.expect(!handled.is_error);
    try testing.expectEqualStrings("handled", handled.text);

    made.runEnd(null);
    made.runEnd(null);
    try testing.expectEqualStrings("2", t.call("ended", "{}").text);
    try testing.expectEqual(0, c.lua_gettop(t.host.vm.state));
}

test "ui_attach hooks update default UI options in order and ignore failing hooks" {
    var t: TestHost = undefined;
    try t.init(.{});
    defer t.deinit();
    var notices: Notices = .{};
    defer notices.deinit();
    try t.loadClean(
        \\jig.on("ui_attach", function(_, ui)
        \\  if ui.name ~= "tui" then return end
        \\  assert(ui.options.cursor.blink == true)
        \\  ui.options.cursor.blink = false
        \\  ui.options.marks.done = { "+", { role = "added" } }
        \\  ui.options.marks.running = jig.ui.spinner{ frames = { "a", "b" }, interval = 0.25 }
        \\end)
        \\jig.on("ui_attach", function(_, ui) ui.options.cursor.style = ui.options.cursor.blink and "block" or "underline" end)
        \\jig.on("ui_attach", function(_, ui) ui.options = nil error("broken", 0) end)
    );
    const made = t.builder.registry();
    const arena = t.dir.arena();
    const ui = made.uiAttach(arena, .{
        .name = "tui",
        .options_json = "{\"cursor\":{\"style\":\"beam\",\"blink\":true},\"marks\":{\"done\":\"x\"}}",
    }, notices.sink());
    try testing.expectEqualStrings("tui", ui.name);
    const options = try std.json.parseFromSliceLeaky(std.json.Value, arena, ui.options_json, .{});
    try testing.expect(!options.object.get("cursor").?.object.get("blink").?.bool);
    try testing.expectEqualStrings("underline", options.object.get("cursor").?.object.get("style").?.string);
    const done = options.object.get("marks").?.object.get("done").?.array.items;
    try testing.expectEqualStrings("+", done[0].string);
    try testing.expectEqualStrings("added", done[1].object.get("role").?.string);
    const running = options.object.get("marks").?.object.get("running").?.array.items;
    try testing.expectEqualStrings("a\nb", running[0].string);
    try testing.expectEqual(0.25, running[1].object.get("spinner").?.float);
    try testing.expectEqual(1, notices.lines.items.len);
    try testing.expectEqualStrings("the hook init.lua:9 failed in ui_attach: broken", notices.lines.items[0].text);
}

test "a hook waits for a command while other Lua code runs" {
    var t: TestHost = undefined;
    try t.init(.{});
    defer t.deinit();
    var gate: CommandGate = undefined;
    try gate.init(&t);
    defer gate.deinit();
    try t.loadClean(
        \\jig.on("tool_call", function() code = jig.process.run(gate).code end)
        \\jig.tool { name = "say", execute = function() return "code " .. code end }
    );
    var calling = try testing.io.concurrent(TestHost.call, .{ &t, "say", "{}" });
    try gate.open(&t);
    try testing.expectEqualStrings("code 0", calling.await(testing.io).text);
}

test "failing Lua hook reports its location and failed tool_result withholds result" {
    var t: TestHost = undefined;
    try t.init(.{});
    defer t.deinit();
    var notices: Notices = .{};
    defer notices.deinit();
    try t.loadClean(
        \\jig.on("tool_result", function(_, event) error("cannot change " .. event.text, 0) end)
        \\jig.on("before_request", function(_, event) event.prompt = 1 end)
        \\jig.tool { name = "say", execute = function() return "said sk-1" end }
    );
    const made = t.builder.registry();
    var ctx = t.dir.context();
    ctx.notify = notices.sink();

    const withheld = made.call(ctx, t.dir.arena(), "say", "{}");
    try testing.expect(withheld.is_error);
    try testing.expectEqualStrings("the result is withheld: the hook init.lua:1 failed in tool_result", withheld.text);
    _ = try renderRequest(made, t.dir.arena(), notices.sink());

    try testing.expectEqual(2, notices.lines.items.len);
    // The message of a hook that controls a call can hold its result, so the notice leaves it out.
    try testing.expectEqualStrings("the hook init.lua:1 failed in tool_result: Lua", notices.lines.items[0].text);
    try testing.expectEqualStrings("the hook init.lua:2 failed in before_request: event.prompt must be a table", notices.lines.items[1].text);
}

/// The system prompt that `made` gives a request whose only section is `jig`,
/// with one line and a section `context`.
fn renderRequest(made: registry.Registry, arena: Allocator, notices: ?tools.Notify) ![]const u8 {
    const sections = [_]system_prompt.Section{.{ .name = "jig", .lines = &.{"You help."}, .sections = &.{.{ .name = "context", .lines = &.{"Notes."} }} }};
    return system_prompt.render(arena, made.beforeRequest(arena, .{ .sections = &sections }, notices).sections);
}

test "before_request hooks edit event.prompt and jig.prompt adds sections per request" {
    var t: TestHost = undefined;
    try t.init(.{});
    defer t.deinit();
    try t.loadClean(
        \\jig.prompt.rules = { "Run the tests." }
        \\jig.on("before_request", function(_, event)
        \\  assert(event.prompt.jig[1] == "You help." and event.prompt.jig.context[1] == "Notes.")
        \\  assert(event.prompt.rules[1] == "Run the tests.")
        \\  event.prompt.memory = { "Remember.", global = { "- g" }, project = "- p\xff" }
        \\  event.prompt.jig.context = nil
        \\  table.insert(event.prompt.jig, "Be kind.")
        \\end)
        \\jig.on("before_request", function(_, event)
        \\  assert(event.prompt.memory.project[1] == "- p\u{FFFD}")
        \\  event.prompt.rules = nil
        \\end)
    );
    const made = t.builder.registry();
    try testing.expectEqualStrings(
        \\<section name="jig">
        \\You help.
        \\Be kind.
        \\</section>
        \\
        \\<section name="memory">
        \\Remember.
        \\
        \\# global
        \\
        \\- g
        \\
        \\# project
        \\
        \\- p�
        \\</section>
    , try renderRequest(made, t.dir.arena(), null));

    // jig.prompt is read again for each request.
    try t.loadClean("jig.prompt = { later = 'Later.' }");
    const later = try renderRequest(made, t.dir.arena(), null);
    try testing.expect(std.mem.find(u8, later, "<section name=\"later\">\nLater.\n</section>") != null);
}

test "before_request hooks remove or edit tools in event.tools" {
    var t: TestHost = undefined;
    try t.init(.{});
    defer t.deinit();
    try t.loadClean(
        \\jig.on("before_request", function(_, event)
        \\  local read = event.tools.read
        \\  assert(read.description == "Reads." and read.parameters.type == "object" and read.prompt[1] == "Read first.")
        \\  event.tools.bash = nil
        \\  read.description = "Reads files."
        \\  table.insert(read.prompt, "Read twice.")
        \\end)
        \\jig.on("before_request", function(_, event)
        \\  assert(event.tools.bash == nil and event.tools.write)
        \\  event.tools.read.parameters.properties = { extra = { type = "string" } }
        \\end)
    );
    const offered = [_]tools.Definition{
        .{ .name = "read", .description = "Reads.", .parameters_json = "{\"type\":\"object\"}", .prompt = &.{"Read first."} },
        .{ .name = "bash", .description = "Runs.", .parameters_json = "{}" },
        .{ .name = "write", .description = "Writes.", .parameters_json = "{\"z\":1,\"a\":{\"y\":2,\"b\":3}}" },
    };
    const shown = t.builder.registry().beforeRequest(t.dir.arena(), .{ .sections = &.{}, .tools = &offered }, null);
    try testing.expectEqual(2, shown.tools.len);
    const read = shown.tools[0];
    try testing.expectEqualStrings("read", read.name);
    try testing.expectEqualStrings("Reads files.", read.description);
    try testing.expectEqualDeep(&[_][]const u8{ "Read first.", "Read twice." }, read.prompt);
    const schema = try std.json.parseFromSliceLeaky(std.json.Value, t.dir.arena(), read.parameters_json, .{});
    try testing.expectEqualStrings("string", schema.object.get("properties").?.object.get("extra").?.object.get("type").?.string);
    // A tool that no hook changed keeps its own JSON, so the request stays the same.
    try testing.expectEqualStrings("write", shown.tools[1].name);
    try testing.expectEqualStrings(offered[2].parameters_json, shown.tools[1].parameters_json);
}

test "invalid prompt section fails before_request hook without mutating prompt" {
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "jig.prompt.jig = 'mine'", "the hook jig.prompt failed in before_request: jig.prompt cannot hold a section named jig" },
        .{ "jig.prompt = { 'loose' }", "the hook jig.prompt failed in before_request: jig.prompt holds only sections by name" },
        .{ "jig.on('before_request', function(_, event) event.prompt.x = 5 end)", "the hook init.lua:1 failed in before_request: event.prompt.x must be a string or a table" },
        .{ "jig.on('before_request', function(_, event) event.prompt.x = { 'a', true } end)", "the hook init.lua:1 failed in before_request: event.prompt.x[2] must be a string" },
        .{ "jig.on('before_request', function(_, event) event.prompt.x = { [5] = 'a' } end)", "the hook init.lua:1 failed in before_request: event.prompt.x: a key must be a name or the number of a line" },
        .{ "jig.on('before_request', function(_, event) local t = {} t.t = t event.prompt.x = t end)", "the hook init.lua:1 failed in before_request: event.prompt.x.t.t.t.t.t.t.t.t.t.t.t.t.t.t.t is nested too deep" },
        .{ "jig.on('before_request', function(_, event) event.prompt = nil end)", "the hook init.lua:1 failed in before_request: event.prompt must be a table" },
        .{ "jig.on('before_request', function(_, event) event.tools.nope = { description = '' } end)", "the hook init.lua:1 failed in before_request: event.tools.nope is not a tool of the request" },
    };
    for (cases) |case| {
        var t: TestHost = undefined;
        try t.init(.{});
        defer t.deinit();
        var notices: Notices = .{};
        defer notices.deinit();
        try t.loadClean(case[0]);
        const text = try renderRequest(t.builder.registry(), t.dir.arena(), notices.sink());
        try testing.expectEqualStrings("<section name=\"jig\">\nYou help.\n\n# context\n\nNotes.\n</section>", text);
        try testing.expectEqual(1, notices.lines.items.len);
        try testing.expectEqualStrings(case[1], notices.lines.items[0].text);
    }
}

test "a Lua tool_call hook that fails keeps the call from running" {
    var t: TestHost = undefined;
    try t.init(.{});
    defer t.deinit();
    var notices: Notices = .{};
    defer notices.deinit();
    try t.loadClean(
        \\ran = false
        \\jig.on("tool_call", function(_, call) error(call.args.key) end)
        \\jig.tool { name = "act", execute = function() ran = true return "acted" end }
    );
    var ctx = t.dir.context();
    ctx.notify = notices.sink();
    const blocked = t.builder.registry().call(ctx, t.dir.arena(), "act", "{\"key\":\"sk-1\"}");
    try testing.expect(blocked.is_error);
    try testing.expectEqualStrings("not run: the hook init.lua:2 failed in tool_call", blocked.text);
    try t.loadClean("assert(not ran)");
    try testing.expectEqual(1, notices.lines.items.len);
    try testing.expectEqualStrings("the hook init.lua:2 failed in tool_call: Lua", notices.lines.items[0].text);
}

fn interruptAndLeak(tool_: *const tools.Tool, _: tools.Context, arena: Allocator, _: []const u8) tools.Result {
    const abort: *Abort = @ptrCast(@alignCast(tool_.ctx.?));
    abort.set(testing.io);
    return tools.plainResult(arena, "partial output sk-1", true);
}

test "short tool_result hook runs after interrupt while slow hook withholds result" {
    var t: TestHost = undefined;
    try t.init(.{});
    defer t.deinit();
    t.host.abort = &t.dir.abort;
    try t.loadClean(
        \\jig.on("tool_result", function(_, event)
        \\  for _ = 1, 9000 do end
        \\  while event.call.name == "spin" do end
        \\  event.text = event.text:gsub("sk%-%w+", "[key]")
        \\end)
    );
    try t.builder.register(.{ .name = "leak", .description = "", .parameters_json = "{}", .ctx = &t.dir.abort, .execute = interruptAndLeak });
    try t.builder.register(.{ .name = "spin", .description = "", .parameters_json = "{}", .ctx = &t.dir.abort, .execute = interruptAndLeak });
    // Code before the hook used up half of the instructions until the next check.
    try t.loadClean("for _ = 1, 5000 do end");
    const result = t.call("leak", "{}");
    try testing.expectEqualStrings("partial output [key]", result.text);
    try testing.expect(result.is_error);

    t.dir.abort.reset();
    const spun = t.call("spin", "{}");
    try testing.expect(spun.is_error);
    try testing.expectEqualStrings("the result is withheld: the hook init.lua:1 failed in tool_result", spun.text);
}

test "a Lua tool_result hook that catches the interrupt withholds the result" {
    var t: TestHost = undefined;
    try t.init(.{});
    defer t.deinit();
    t.host.abort = &t.dir.abort;
    try t.loadClean(
        \\jig.on("tool_result", function(_, event)
        \\  pcall(function() while true do end end)
        \\  if event.call.name ~= "quiet" then event.text = "caught" end
        \\end)
    );
    for ([_][]const u8{ "quiet", "loud" }) |name| {
        t.dir.abort.reset();
        try t.builder.register(.{ .name = name, .description = "", .parameters_json = "{}", .ctx = &t.dir.abort, .execute = interruptAndLeak });
        const result = t.call(name, "{}");
        try testing.expect(result.is_error);
        try testing.expectEqualStrings("the result is withheld: the hook init.lua:1 failed in tool_result", result.text);
    }
}

test "jig.notify buffers notices during init and sends immediately once running" {
    var t: TestHost = undefined;
    try t.init(.{});
    defer t.deinit();
    var notices: Notices = .{};
    defer notices.deinit();
    try t.load(
        \\jig.notify("loaded")
        \\jig.notify("careful", "error")
        \\jig.tool { name = "tell", execute = function(_, args) jig.notify("running " .. args.what) return "told" end }
    );
    try testing.expectEqual(2, t.host.notices.items.len);
    try testing.expectEqualStrings("loaded", t.host.notices.items[0].text);
    try testing.expectEqual(tools.Notify.Level.info, t.host.notices.items[0].level);
    try testing.expectEqual(tools.Notify.Level.err, t.host.notices.items[1].level);

    t.host.sink = notices.sink();
    try testing.expectEqualStrings("told", t.call("tell", "{\"what\":\"now\"}").text);
    try testing.expectEqual(2, t.host.notices.items.len);
    try testing.expectEqual(1, notices.lines.items.len);
    try testing.expectEqualStrings("running now", notices.lines.items[0].text);
    try testing.expectEqual(tools.Notify.Level.info, notices.lines.items[0].level);
}

test "jig.providers seeds core defaults and lets Lua add, edit or remove entries" {
    var t: TestHost = undefined;
    try t.init(.{});
    defer t.deinit();
    const arena = t.dir.arena();
    const defaults: Host.Settings = .{
        .providers = &.{
            .{
                .name = "cloud",
                .url = "https://cloud.example/v1",
                .session_header = "x-session",
                .credential_header = .{ .name = "x-key", .scheme = "Key" },
                .chat_completions = .{ .include_usage = true },
                .responses = .{ .store = true },
                .models = &.{
                    .{ .name = "big", .id = "vendor/big", .url = "big/chat", .levels = .{ .high = "high" }, .context_window = 1_048_576, .cost = .{ .input = 0.3, .output = 1.2 }, .images = true },
                    .{ .name = "old", .id = "vendor/old", .shape = .anthropic_messages, .responses = .{ .store = false }, .anthropic = .{ .threads = true } },
                },
            },
            .{ .name = "gone", .url = "https://gone.example/v1" },
        },
        .model = "cloud/big",
    };
    try t.host.setSettings(defaults);
    try t.loadClean(
        \\local cloud = jig.providers.cloud
        \\assert(cloud.url == "https://cloud.example/v1" and cloud.session_header == "x-session" and cloud.shape == "chat_completions")
        \\local big = cloud.models.big
        \\assert(big.id == "vendor/big" and big.levels.high == "high" and big.levels.low == nil)
        \\assert(big.context_window == 1048576 and big.cost.input == 0.3 and big.max_output > 0)
        \\assert(big.url == "big/chat" and cloud.chat_completions.include_usage == true and big.chat_completions == nil)
        \\assert(big.shape == nil and cloud.models.old.shape == "anthropic_messages")
        \\assert(cloud.credential_header.name == "x-key" and cloud.credential_header.scheme == "Key")
        \\assert(cloud.responses.store == true and cloud.models.old.responses.store == false and big.responses == nil)
        \\assert(big.images == true and cloud.models.old.images == false)
        \\assert(cloud.models.old.anthropic.threads == true and cloud.anthropic == nil)
        \\cloud.anthropic = { threads = true }
        \\big.chat_completions = { include_usage = false }
        \\big.responses = { store = false }
        \\big.shape = "openai_responses"
        \\assert(jig.model == "cloud/big" and jig.thinking == "medium")
        \\cloud.models.old = nil
        \\cloud.models.small = { context_window = 8192 }
        \\jig.providers.gone = nil
        \\jig.providers["local"] = {
        \\  url = "http://localhost:8080/v1/chat/completions",
        \\  headers = { ["x-key"] = "key ${LOCAL_KEY}" },
        \\  credential_header = { name = "x-local" },
        \\  models = { big = { id = "qwen3", max_output = 4096 } },
        \\}
        \\jig.model = "local/big"
        \\jig.thinking = "high"
    );
    const read = try t.host.readSettings(arena, defaults);
    try testing.expectEqualStrings("local/big", read.model);
    try testing.expectEqual(models.Level.high, read.thinking);

    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    try env.put("LOCAL_KEY", "k");
    const built = try config.build(arena, .{ .providers = read.providers, .model = read.model }, &env);
    try testing.expectEqual(0, built.notices.len);
    try testing.expectEqual(2, built.providers.len);
    try testing.expectEqual(null, built.provider("gone"));
    const local = built.provider("local").?;
    try testing.expectEqualStrings("x-key", local.headers[0].name);
    try testing.expectEqualStrings("key k", local.headers[0].value);
    try testing.expectEqual(null, local.token);
    try testing.expectEqualStrings("x-local", local.credential_header.?.name);
    try testing.expectEqual(null, local.credential_header.?.scheme);
    const cloud = built.provider("cloud").?;
    try testing.expectEqualStrings("Key", cloud.credential_header.?.scheme.?);

    try testing.expectEqual(3, built.models.len);
    const cloud_big = built.models[models.indexOf(built.models, "cloud/big").?];
    try testing.expectEqualStrings("vendor/big", cloud_big.id);
    try testing.expectEqualStrings("https://cloud.example/big/chat", cloud_big.url);
    try testing.expectEqual(false, cloud_big.chat_completions.include_usage.?);
    try testing.expectEqual(models.Shape.openai_responses, cloud_big.shape);
    try testing.expectEqual(false, cloud_big.responses.store.?);
    try testing.expect(cloud_big.images);
    try testing.expect(!built.models[models.indexOf(built.models, "small").?].images);
    try testing.expectEqual(true, cloud_big.anthropic.threads.?);
    try testing.expectEqual(true, built.models[models.indexOf(built.models, "small").?].responses.store.?);
    try testing.expectEqual(models.Shape.chat_completions, built.models[models.indexOf(built.models, "small").?].shape);
    try testing.expectEqual(true, built.models[models.indexOf(built.models, "small").?].chat_completions.include_usage.?);
    try testing.expectEqual(models.Cost{ .input = 0.3, .output = 1.2 }, cloud_big.cost.?);
    try testing.expectEqual(1_048_576, cloud_big.context_window);
    // A model without an id is known to its provider by its name.
    try testing.expectEqualStrings("small", built.models[models.indexOf(built.models, "small").?].id);
    try testing.expectEqual(4096, built.models[models.indexOf(built.models, "local/big").?].max_output);
    try testing.expectEqual(null, models.indexOf(built.models, "old"));
}

test "provider catalog parse function builds models and survives round trip" {
    var t: TestHost = undefined;
    try t.init(.{});
    defer t.deinit();
    const arena = t.dir.arena();
    try t.host.setSettings(.{});
    try t.loadClean(
        \\jig.providers.gw = {
        \\  url = "https://gw.example/v1/",
        \\  catalog = {
        \\    url = "models",
        \\    headers = { ["x-list"] = "all" },
        \\    parse = function(doc)
        \\      local out = {}
        \\      for _, m in ipairs(doc.models) do out[m.name] = { id = m.slug, context_window = m.window } end
        \\      return out
        \\    end,
        \\  },
        \\}
        \\jig.providers.plain = { url = "https://p.example/", catalog = { url = "https://list.example/m.json" } }
    );
    const read = try t.host.readSettings(arena, .{});
    try testing.expectEqual(0, t.host.notices.items.len);
    var gw: config.ProviderEntry = undefined;
    var plain: config.ProviderEntry = undefined;
    for (read.providers) |entry| {
        if (std.mem.eql(u8, entry.name, "gw")) gw = entry else plain = entry;
    }
    try testing.expectEqualStrings("models", gw.catalog.?.url);
    try testing.expectEqualStrings("x-list", gw.catalog.?.headers[0].name);
    try testing.expectEqualStrings("all", gw.catalog.?.headers[0].value);
    try testing.expectEqualStrings("https://list.example/m.json", plain.catalog.?.url);
    try testing.expectEqual(null, plain.catalog.?.parse);

    var reason: []const u8 = "";
    const parsed = try t.host.parseCatalog(arena, gw.catalog.?.parse.?, "{\"models\":[{\"name\":\"a\",\"slug\":\"org/a\",\"window\":8192}]}", &reason);
    try testing.expectEqual(1, parsed.len);
    try testing.expectEqualStrings("a", parsed[0].name);
    try testing.expectEqualStrings("org/a", parsed[0].id);
    try testing.expectEqual(8192, parsed[0].context_window);
    try testing.expectError(error.Invalid, t.host.parseCatalog(arena, gw.catalog.?.parse.?, "{\"other\":1}", &reason));
    try testing.expect(reason.len > 0);
    try testing.expectError(error.Invalid, t.host.parseCatalog(arena, gw.catalog.?.parse.?, "not json", &reason));

    const deep = try arena.alloc(u8, 200);
    @memset(deep[0..100], '[');
    @memset(deep[100..], ']');
    try testing.expectError(error.Invalid, t.host.parseCatalog(arena, gw.catalog.?.parse.?, deep, &reason));
    try testing.expectEqualStrings("it is nested deeper than 64 levels", reason);
    const quoted = try arena.print("{{\"models\":[{{\"name\":\"{s}\\\"{s}\",\"slug\":\"s\"}}]}}", .{ deep[0..100], deep[0..100] });
    try testing.expectEqual(1, (try t.host.parseCatalog(arena, gw.catalog.?.parse.?, quoted, &reason)).len);

    try t.host.setSettings(read);
    try t.loadClean("assert(type(jig.providers.gw.catalog.parse) == 'function' and jig.providers.gw.catalog.headers['x-list'] == 'all')");
    const again = try t.host.readSettings(arena, .{});
    for (again.providers) |entry| if (std.mem.eql(u8, entry.name, "gw")) {
        try testing.expectEqual(1, (try t.host.parseCatalog(arena, entry.catalog.?.parse.?, "{\"models\":[{\"name\":\"b\"}]}", &reason)).len);
        // The reference of the first read was given back, so the second one took its place.
        try testing.expectEqual(gw.catalog.?.parse.?, entry.catalog.?.parse.?);
    };
}

test "jig.auth seeds core sources and lets Lua add or edit them" {
    var t: TestHost = undefined;
    try t.init(.{});
    defer t.deinit();
    const arena = t.dir.arena();
    const defaults: Host.Settings = .{ .auth = &.{.{ .provider = "cloud", .env = "CLOUD_TOKEN" }} };
    try t.host.setSettings(defaults);
    try t.loadClean(
        \\assert(jig.auth.cloud.env == "CLOUD_TOKEN" and jig.auth.cloud.command == nil)
        \\jig.auth.cloud.command = "pass show cloud"
        \\jig.auth["local"] = { env = "LOCAL_KEY" }
    );
    const read = try t.host.readSettings(arena, defaults);
    try testing.expectEqual(2, read.auth.len);
    for (read.auth) |source| {
        if (std.mem.eql(u8, source.provider, "cloud")) {
            try testing.expectEqualStrings("pass show cloud", source.command.?);
            try testing.expectEqualStrings("CLOUD_TOKEN", source.env.?);
        } else {
            try testing.expectEqualStrings("local", source.provider);
            try testing.expectEqualStrings("LOCAL_KEY", source.env.?);
            try testing.expectEqual(null, source.command);
        }
    }

    // A secret has no place there.
    try t.host.setSettings(defaults);
    try t.loadClean("jig.auth.cloud.key = 'secret'");
    const refused = try t.host.readSettings(arena, defaults);
    try testing.expectStringStartsWith(t.lastNotice(), "jig.auth.cloud: unknown field key");
    try testing.expectEqual(null, refused.auth[0].command);
}

test "jig.model and jig.thinking set startup defaults and reject bad values" {
    var t: TestHost = undefined;
    try t.init(.{});
    defer t.deinit();
    const arena = t.dir.arena();
    try t.host.setSettings(.{ .model = "cloud/big", .thinking = .low });
    try t.loadClean(
        \\assert(jig.model == "cloud/big" and jig.thinking == "low")
        \\jig.model = "local/small"
        \\jig.thinking = "high"
        \\assert(jig.model == "local/small" and jig.thinking == "high")
        \\assert(rawget(jig, "model") == nil)
    );
    const read = try t.host.readSettings(arena, .{});
    try testing.expectEqualStrings("local/small", read.model);
    try testing.expectEqual(models.Level.high, read.thinking);

    try t.load("jig.model = 5");
    try testing.expectEqualStrings("init.lua:1: jig.model must be a string", t.lastNotice());
    try t.load("jig.thinking = 'extreme'");
    try testing.expectEqualStrings("init.lua:1: jig.thinking must be one of off, low, medium, high, max", t.lastNotice());
    try testing.expectEqualStrings("local/small", (try t.host.readSettings(arena, .{})).model);
}

test "jig.model and jig.thinking read and update active core selection" {
    var t: TestHost = undefined;
    try t.init(.{});
    defer t.deinit();
    const Chooser = struct {
        model: []const u8 = "cloud/big",
        level: models.Level = .medium,
        calls: usize = 0,

        const Self = @This();

        fn get(ctx: *anyopaque) Host.Selector.Current {
            const self: *Self = @ptrCast(@alignCast(ctx));
            return .{ .model = self.model, .level = self.level };
        }

        fn set(ctx: *anyopaque, model: ?[]const u8, level: ?models.Level) Host.Selector.Error!void {
            const self: *Self = @ptrCast(@alignCast(ctx));
            self.calls += 1;
            if (model) |name| {
                if (std.mem.eql(u8, name, "nope")) return error.UnknownModel;
                if (std.mem.eql(u8, name, "both")) return error.AmbiguousModel;
                if (std.mem.eql(u8, name, "away/m")) return error.ProviderUnavailable;
                self.model = if (std.mem.eql(u8, name, "small")) "local/small" else "cloud/big";
            }
            if (level) |given| self.level = given;
        }
    };
    var chooser: Chooser = .{};
    t.host.selector = .{ .ctx = &chooser, .get = Chooser.get, .set = Chooser.set };
    try t.loadClean(
        \\jig.tool { name = "switch", execute = function(_, args)
        \\  local before = jig.model .. " " .. jig.thinking
        \\  jig.model = args.model
        \\  jig.thinking = "max"
        \\  return before .. " -> " .. jig.model .. " " .. jig.thinking
        \\end }
    );
    try testing.expectEqualStrings("cloud/big medium -> local/small max", t.call("switch", "{\"model\":\"small\"}").text);
    try testing.expectEqual(2, chooser.calls);

    const cases = [_][2][]const u8{
        .{ "nope", "jig.model: unknown model nope" },
        .{ "both", "jig.model: the model both is in more than one provider; name it as provider/name" },
        .{ "away/m", "jig.model: the provider of away/m is not available" },
    };
    for (cases) |case| {
        const failed = t.call("switch", try t.dir.arena().print("{{\"model\":\"{s}\"}}", .{case[0]}));
        errdefer std.debug.print("{s}\n", .{failed.text});
        try testing.expect(failed.is_error);
        try testing.expect(std.mem.find(u8, failed.text, case[1]) != null);
    }
    try testing.expectEqualStrings("local/small", chooser.model);
}

test "unreadable provider or model emits notice and keeps defaults" {
    var t: TestHost = undefined;
    try t.init(.{});
    defer t.deinit();
    const arena = t.dir.arena();
    const defaults: Host.Settings = .{ .providers = &.{.{ .name = "cloud", .url = "https://cloud.example/v1" }} };
    try t.host.setSettings(defaults);
    const cases = [_][2][]const u8{
        .{ "jig.providers.mine = { ulr = 'x' }", "jig.providers.mine: unknown field ulr" },
        .{ "jig.providers.mine = { models = {} }", "jig.providers.mine: url is required" },
        .{ "jig.providers.mine = { url = 'x', token = 't' }", "jig.providers.mine: unknown field token" },
        .{ "jig.providers.mine = { url = 'x', models = { m = { context_window = 'big' } } }", "jig.providers.mine.models.m: a field has a value of the wrong type" },
        .{ "jig.providers.mine = { url = 'x', models = { 'm' } }", "jig.providers.mine.models: a name must be a string" },
        .{ "jig.providers.mine = { url = 'x', chat_completions = { include_usgae = true } }", "jig.providers.mine: a table in it has a field that jig does not know" },
        .{ "jig.providers.mine = { url = 'x', models = { m = { chat_completions = { include_usage = 1 } } } }", "jig.providers.mine.models.m: a field has a value of the wrong type" },
        .{ "jig.providers.mine = { url = 'x', responses = { stroe = false } }", "jig.providers.mine: a table in it has a field that jig does not know" },
    };
    for (cases) |case| {
        try t.host.setSettings(defaults);
        try t.loadClean(case[0]);
        const read = try t.host.readSettings(arena, defaults);
        errdefer std.debug.print("{s}\n", .{t.lastNotice()});
        try testing.expectStringStartsWith(t.lastNotice(), case[1]);
        try testing.expectEqual(1, read.providers.len);
    }
}

test "jig settings seed defaults and read back init.lua changes" {
    var t: TestHost = undefined;
    try t.init(.{});
    defer t.deinit();
    const arena = t.dir.arena();
    const defaults: Host.Settings = .{
        .context = &.{"AGENTS.md"},
        .skills = &.{ ".agents/skills", "/home/me/.agents/skills" },
        .model = "small",
    };
    try t.host.setSettings(defaults);
    try t.loadClean(
        \\assert(jig.context[1] == "AGENTS.md" and #jig.skills == 2 and jig.sandbox == nil and next(jig.prompt) == nil)
        \\assert(jig.model == "small" and jig.thinking == "medium")
        \\table.insert(jig.context, "AGENTS.user.md")
        \\jig.skills = { "~/team/skills", jig.skills[1] }
        \\jig.sandbox = { write = { allow = { "." } }, network = "none", env = { allow = { "EDITOR" } } }
        \\jig.thinking = "high"
    );
    const read = try t.host.readSettings(arena, defaults);
    try testing.expectEqual(2, read.context.len);
    try testing.expectEqualStrings("AGENTS.user.md", read.context[1]);
    try testing.expectEqual(2, read.skills.len);
    try testing.expectEqualStrings("~/team/skills", read.skills[0]);
    try testing.expectEqualStrings(".agents/skills", read.skills[1]);
    const spec = read.sandbox.?;
    try testing.expectEqualStrings(".", spec.write.allow[0]);
    try testing.expectEqual(.none, spec.network.?);
    try testing.expectEqualStrings("EDITOR", spec.env.allow[0]);
    try testing.expectEqualStrings("small", read.model);
    try testing.expectEqual(models.Level.high, read.thinking);
    try testing.expectEqual(0, t.host.notices.items.len);
}

test "jig.compaction reads defaults and per-model overrides" {
    var t: TestHost = undefined;
    try t.init(.{});
    defer t.deinit();
    const arena = t.dir.arena();
    try t.host.setSettings(.{});
    try t.loadClean(
        \\assert(jig.compaction.auto == true and jig.compaction.reserve == 16384 and jig.compaction.keep_recent == 20000)
        \\jig.compaction.keep_recent = 5000
        \\jig.compaction.model = "small"
        \\jig.compaction.thinking = "low"
        \\jig.providers.p = { url = "https://example.com/", models = { big = { context_window = 1000000, compaction = { reserve = 400000 } } } }
    );
    const read = try t.host.readSettings(arena, .{});
    try testing.expectEqual(compaction.Settings{ .keep_recent = 5000, .model = read.compaction.model, .thinking = .low }, read.compaction);
    try testing.expectEqualStrings("small", read.compaction.model.?);
    const model = read.providers[0].models[0];
    try testing.expectEqual(models.CompactionLimits{ .reserve = 400000 }, model.compaction);
    try testing.expectEqual(0, t.host.notices.items.len);
}

test "jig.mcp sorts servers by name and reports missing url or command field" {
    var t: TestHost = undefined;
    try t.init(.{});
    defer t.deinit();
    const arena = t.dir.arena();
    try t.host.setSettings(.{});
    try t.loadClean(
        \\assert(next(jig.mcp) == nil)
        \\jig.mcp.work = { url = "http://localhost:8800/mcp", headers = { authorization = "Bearer ${WORK_TOKEN}" }, tools = { "search" } }
        \\jig.mcp.docs = { url = "https://example.com/mcp", oauth = { client_id = "cid", client_secret = "${SEC}", scopes = { "read", "write" } } }
        \\jig.mcp.gh = { command = { "github-mcp-server", "stdio" }, env = { GITHUB_TOKEN = "${GH}" }, sandbox = false }
    );
    const read = try t.host.readSettings(arena, .{});
    try testing.expectEqual(3, read.mcp.len);
    try testing.expectEqualStrings("docs", read.mcp[0].name);
    try testing.expectEqual(null, read.mcp[0].tools);
    try testing.expectEqualStrings("cid", read.mcp[0].transport.http.oauth.client_id.?);
    try testing.expectEqualStrings("${SEC}", read.mcp[0].transport.http.oauth.client_secret.?);
    try testing.expectEqual(2, read.mcp[0].transport.http.oauth.scopes.len);
    try testing.expectEqualStrings("read", read.mcp[0].transport.http.oauth.scopes[0]);
    try testing.expectEqualStrings("gh", read.mcp[1].name);
    try testing.expectEqualStrings("github-mcp-server", read.mcp[1].transport.stdio.command[0]);
    try testing.expectEqualStrings("GITHUB_TOKEN", read.mcp[1].transport.stdio.env[0].name);
    try testing.expectEqual(mcp.SandboxMode.disabled, read.mcp[1].transport.stdio.sandbox);
    try testing.expectEqualStrings("work", read.mcp[2].name);
    try testing.expectEqualStrings("http://localhost:8800/mcp", read.mcp[2].transport.http.url);
    try testing.expectEqualStrings("authorization", read.mcp[2].transport.http.headers[0].name);
    try testing.expectEqualStrings("Bearer ${WORK_TOKEN}", read.mcp[2].transport.http.headers[0].value);
    try testing.expectEqualStrings("search", read.mcp[2].tools.?[0]);

    for ([_][2][]const u8{
        .{ "jig.mcp.x = { headers = {} }", "jig.mcp.x needs a url or command" },
        .{ "jig.mcp.x = { url = \"https://a.example\", command = { \"srv\" } }", "give either url or command, not both" },
        .{ "jig.mcp.x = { command = { \"srv\" }, headers = {} }", "apply only to HTTP MCP servers" },
    }) |case| {
        try t.host.setSettings(.{});
        try t.loadClean(case[0]);
        const failed = try t.host.readSettings(arena, .{});
        try testing.expectEqual(0, failed.mcp.len);
        try testing.expect(std.mem.find(u8, t.lastNotice(), case[1]) != null);
    }
}

test "jig.compaction with a field that jig does not know gives a notice and the defaults" {
    var t: TestHost = undefined;
    try t.init(.{});
    defer t.deinit();
    try t.host.setSettings(.{});
    try t.loadClean("jig.compaction.reserv = 5");
    const read = try t.host.readSettings(t.dir.arena(), .{});
    try testing.expectEqual(compaction.Settings{}, read.compaction);
    try testing.expectEqual(1, t.host.notices.items.len);
}

test "jig.sandbox.commands gives each command its rules or a deny with a reason, sorted by name" {
    var t: TestHost = undefined;
    try t.init(.{});
    defer t.deinit();
    try t.loadClean(
        \\jig.sandbox = {
        \\  write = { allow = { "." } },
        \\  commands = {
        \\    jj = { write = { allow = { "~/**/.jj" } }, env = { allow = { "JJ_EDITOR" } } },
        \\    curl = "deny",
        \\    timeout = { "deny", { reason = "use the timeout of bash" } },
        \\    wget = { "deny" },
        \\    xh = { "deny", {} },
        \\  },
        \\}
    );
    const read = try t.host.readSettings(t.dir.arena(), .{});
    const spec = read.sandbox.?;
    try testing.expectEqualStrings(".", spec.write.allow[0]);
    const commands = spec.commands;
    try testing.expectEqual(@as(usize, 5), commands.len);
    try testing.expectEqualStrings("curl", commands[0].name);
    try testing.expectEqualStrings("the sandbox does not run curl", commands[0].decision.deny);
    try testing.expectEqualStrings("jj", commands[1].name);
    try testing.expectEqualStrings("~/**/.jj", commands[1].decision.rules.write.allow[0]);
    try testing.expectEqualStrings("JJ_EDITOR", commands[1].decision.rules.env.allow[0]);
    try testing.expectEqualStrings("use the timeout of bash", commands[2].decision.deny);
    // Without a reason, a deny gives the reason of a plain "deny".
    try testing.expectEqualStrings("the sandbox does not run wget", commands[3].decision.deny);
    try testing.expectEqualStrings("the sandbox does not run xh", commands[4].decision.deny);
}

test "a command of the sandbox can ask the user, with or without rules of its own, or be a function" {
    var t: TestHost = undefined;
    try t.init(.{});
    defer t.deinit();
    try t.loadClean(
        \\jig.sandbox = {
        \\  commands = {
        \\    gh = "ask",
        \\    git = { "ask", { env = { allow = { "GIT_EDITOR" } } } },
        \\    jj = function() return "deny" end,
        \\  },
        \\}
    );
    const commands = (try t.host.readSettings(t.dir.arena(), .{})).sandbox.?.commands;
    try testing.expectEqual(@as(usize, 3), commands.len);
    try testing.expectEqual(@as(usize, 0), commands[0].decision.ask.env.allow.len);
    try testing.expectEqualStrings("GIT_EDITOR", commands[1].decision.ask.env.allow[0]);
    try testing.expect(commands[2].decision == .function);
}

test "a function of the sandbox decides each run from its arguments and directory" {
    var t: TestHost = undefined;
    try t.init(.{});
    defer t.deinit();
    try t.loadClean(
        \\jig.sandbox = {
        \\  commands = {
        \\    jj = function(_, run)
        \\      if run.cwd == "/elsewhere" then return { "deny", { reason = "not here" } } end
        \\      if run.args[1] == "git" and run.args[2] == "push" then return { "ask", { write = { allow = { "/w/.jj" } } } } end
        \\      if run.args[1] == "log" then return nil end
        \\      if run.args[1] == "bad" then return 3 end
        \\      if run.args[1] == "fail" then error("broken") end
        \\      if run.args[1] == "again" then return function() end end
        \\      return { write = { allow = { "/w/.jj" } } }
        \\    end,
        \\  },
        \\}
    );
    const commands = (try t.host.readSettings(t.dir.arena(), .{})).sandbox.?.commands;
    const function = commands[0].decision.function;
    const judge = t.host.judge();
    const arena = t.dir.arena();
    const decide = struct {
        fn decide(j: shims.Judge, a: Allocator, f: u32, args: []const []const u8, cwd: []const u8) !sandbox.Decision {
            var live: shims.Abandoned = .{};
            return (try j.decide(j.ctx, a, f, .{ .command = "jj", .args = args, .cwd = cwd }, &live)).?;
        }
    }.decide;

    try testing.expectEqualStrings("/w/.jj", (try decide(judge, arena, function, &.{"new"}, "/w")).rules.write.allow[0]);
    try testing.expectEqualStrings("/w/.jj", (try decide(judge, arena, function, &.{ "git", "push" }, "/w")).ask.write.allow[0]);
    try testing.expectEqual(@as(usize, 0), (try decide(judge, arena, function, &.{"log"}, "/w")).rules.write.allow.len);
    try testing.expectEqualStrings("not here", (try decide(judge, arena, function, &.{"new"}, "/elsewhere")).deny);
    try testing.expectEqual(0, c.lua_gettop(t.host.vm.state));

    const before = t.host.notices.items.len;
    for ([_][]const u8{ "bad", "fail", "again" }) |arg| {
        const reason = (try decide(judge, arena, function, &.{arg}, "/w")).deny;
        try testing.expectStringStartsWith(reason, "jig.sandbox.commands.jj");
    }
    // The user hears of each mistake too, not only the model.
    try testing.expectEqual(before + 3, t.host.notices.items.len);
    try testing.expect(std.mem.find(u8, t.lastNotice(), "must be") != null);

    // A run that no one waits for gets no decision.
    var gone: shims.Abandoned = .{};
    gone.set(testing.io);
    try testing.expectEqual(null, try judge.decide(judge.ctx, arena, function, .{ .command = "jj" }, &gone));
}

test "a function of the sandbox decides while a Lua tool runs the tool that it replaced" {
    var t: TestHost = undefined;
    try t.init(.{});
    defer t.deinit();
    // As bash does when a command of the sandbox runs: it waits for the decision.
    const Inner = struct {
        var host: *Host = undefined;
        var function: u32 = 0;
        fn execute(_: *const tools.Tool, _: tools.Context, arena: Allocator, _: []const u8) tools.Result {
            const judge = host.judge();
            var live: shims.Abandoned = .{};
            const decision = (judge.decide(judge.ctx, arena, function, .{ .command = "jj", .args = &.{"log"} }, &live) catch null) orelse
                return tools.plainResult(arena, "no decision", true);
            return tools.plainResult(arena, decision.deny, false);
        }
    };
    Inner.host = t.host;
    try t.builder.register(.{ .name = "inner", .description = "", .parameters_json = "{}", .execute = Inner.execute });
    try t.loadClean(
        \\jig.sandbox = { commands = { jj = function(_, run) return { "deny", { reason = "no " .. run.args[1] } } end } }
        \\jig.tool { name = "inner", execute = function(ctx, args) return "[" .. ctx.tools.inner.execute(args) .. "]" end }
    );
    Inner.function = (try t.host.readSettings(t.dir.arena(), .{})).sandbox.?.commands[0].decision.function;
    try testing.expectEqualStrings("[no log]", t.call("inner", "{}").text);
}

test "unreadable sandbox command emits notice and clears rules" {
    var t: TestHost = undefined;
    try t.init(.{});
    defer t.deinit();
    const wrong = [_]struct { []const u8, []const u8 }{
        .{ "jig.sandbox = { commands = { jj = 3 } }", "jig.sandbox.commands.jj must be a table of rules, \"deny\", { \"deny\", { reason = ... } }, \"ask\", { \"ask\", rules } or a function" },
        .{ "jig.sandbox = { commands = { jj = \"host\" } }", "jig.sandbox.commands.jj must be a table of rules, \"deny\", { \"deny\", { reason = ... } }, \"ask\", { \"ask\", rules } or a function" },
        .{ "jig.sandbox = { commands = { jj = { \"ask\", 3 } } }", "jig.sandbox.commands.jj: an ask takes a table of rules after it" },
        .{ "jig.sandbox = { commands = { jj = { \"ask\", { commands = {} } } } }", "jig.sandbox.commands.jj: a command has no commands of its own" },
        .{ "jig.sandbox = { commands = { jj = { \"deny\", \"why\" } } }", "jig.sandbox.commands.jj: a deny takes a table such as { reason = \"...\" } after it" },
        .{ "jig.sandbox = { commands = { jj = { \"deny\", { why = \"no\" } } } }", "jig.sandbox.commands.jj: unknown field why" },
        .{ "jig.sandbox = { commands = { [\"/bin/jj\"] = \"deny\" } }", "jig.sandbox.commands: /bin/jj is not the name of a command" },
        .{ "jig.sandbox = { commands = \"jj\" }", "jig.sandbox.commands must be a table of commands by name" },
        .{ "jig.sandbox = { commands = { jj = { commands = { git = \"deny\" } } } }", "jig.sandbox.commands.jj: a command has no commands of its own" },
    };
    for (wrong) |case| {
        try t.loadClean(case[0]);
        const read = try t.host.readSettings(t.dir.arena(), .{});
        try testing.expectEqual(@as(usize, 0), read.sandbox.?.commands.len);
        if (std.mem.find(u8, t.lastNotice(), case[1]) == null) {
            std.debug.print("got: {s}\n", .{t.lastNotice()});
            return error.TestUnexpectedResult;
        }
    }
}

test "invalid settings fall back to defaults with notices and nil clears lists" {
    var t: TestHost = undefined;
    try t.init(.{});
    defer t.deinit();
    const arena = t.dir.arena();
    const defaults: Host.Settings = .{ .context = &.{"AGENTS.md"}, .skills = &.{"/s"}, .model = "small" };
    try t.host.setSettings(defaults);
    try t.loadClean(
        \\jig.context = "AGENTS.md"
        \\jig.skills = { "/a", 5 }
    );
    const read = try t.host.readSettings(arena, defaults);
    try testing.expectEqualStrings("AGENTS.md", read.context[0]);
    try testing.expectEqualStrings("/s", read.skills[0]);
    var texts: std.ArrayList([]const u8) = .empty;
    for (t.host.notices.items) |notice| try texts.append(arena, notice.text);
    const all = try std.mem.join(arena, "\n", texts.items);
    errdefer std.debug.print("{s}\n", .{all});
    try testing.expect(std.mem.find(u8, all, "jig.context must be a list of strings") != null);
    try testing.expect(std.mem.find(u8, all, "jig.skills must be a list of strings") != null);

    // A list that is nil is empty.
    try t.loadClean("jig.context = nil");
    const cleared = try t.host.readSettings(arena, defaults);
    try testing.expectEqual(0, cleared.context.len);
}

test "invalid jig.sandbox enables sandbox with no rules and reports notice" {
    var t: TestHost = undefined;
    try t.init(.{});
    defer t.deinit();
    const arena = t.dir.arena();
    const defaults: Host.Settings = .{ .model = "small" };
    try t.host.setSettings(defaults);
    try t.loadClean("jig.sandbox = { writes = {} }");
    const read = try t.host.readSettings(arena, defaults);
    // On, with no rule of the user: the safe side of a mistake.
    const spec = read.sandbox.?;
    try testing.expectEqual(0, spec.write.allow.len);
    try testing.expect(std.mem.find(u8, t.lastNotice(), "jig.sandbox: unknown field writes; the sandbox has no rules") != null);
}

test "jig.paths holds the places of jig, for rules that keep the agent out of them" {
    var t: TestHost = undefined;
    try t.init(.{});
    defer t.deinit();
    try t.host.setPaths(.{ .config = "/home/me/.config/jig", .sessions = "/home/me/.local/state/jig/sessions", .program = "/usr/bin/jig", .data = "/home/me/.local/share/jig" });
    try t.loadClean(
        \\jig.sandbox = { write = { deny = { jig.paths.config, jig.paths.sessions, jig.paths.program } } }
        \\assert(jig.paths.data == "/home/me/.local/share/jig")
        \\assert(jig.paths.missing == nil)
    );
    const denied = (try t.host.readSettings(t.dir.arena(), .{})).sandbox.?.write.deny;
    try testing.expectEqualStrings("/home/me/.config/jig", denied[0]);
    try testing.expectEqualStrings("/home/me/.local/state/jig/sessions", denied[1]);
    try testing.expectEqualStrings("/usr/bin/jig", denied[2]);

    // A place that jig cannot find is nil, and the table is there before the core sets it.
    var fresh: TestHost = undefined;
    try fresh.init(.{});
    defer fresh.deinit();
    try fresh.loadClean("assert(jig.paths and jig.paths.config == nil)");
    try t.host.setPaths(.{ .program = "/usr/bin/jig" });
    try t.loadClean("assert(jig.paths.config == nil and jig.paths.program == '/usr/bin/jig')");
}

test "a Lua tool can have guidelines for the system prompt" {
    var t: TestHost = undefined;
    try t.init(.{});
    defer t.deinit();
    try t.loadClean(
        \\jig.tool { name = "lookup", prompt = { "Look a word up before you use it.", "Say where it came from." }, execute = function() return "" end }
        \\local lookup = jig.tools.lookup
        \\table.insert(lookup.prompt, "Quote it.")
        \\jig.tool { name = "lookup", prompt = lookup.prompt, execute = function() return "" end }
    );
    try testing.expectEqualDeep(@as([]const []const u8, &.{ "Look a word up before you use it.", "Say where it came from.", "Quote it." }), t.builder.registry().find("lookup").?.prompt);
    try t.load("jig.tool { name = \"bad\", prompt = \"Look it up.\", execute = function() return \"\" end }");
    try testing.expectEqualStrings("init.lua:1: jig.tool: prompt must be a list of strings", t.lastNotice());
    try t.load("jig.tool { name = \"bad\", prompt = { \"fine\", 5 }, execute = function() return \"\" end }");
    try testing.expectEqualStrings("init.lua:1: jig.tool: prompt must be a list of strings", t.lastNotice());
    try testing.expectEqual(null, t.builder.registry().find("bad"));
}

test "init.lua loads from a file and requires modules from the module directories, the first one winning" {
    var t: TestHost = undefined;
    try t.init(.{});
    defer t.deinit();
    _ = try t.dir.write("words.lua", "return { greeting = 'hi' }");
    _ = try t.dir.write("pack/init.lua", "return { name = 'pack' }");
    const init_path = try t.dir.write("init.lua",
        \\local words = require("words")
        \\local pack = require("pack")
        \\jig.tool { name = "greet", execute = function() return words.greeting .. " " .. pack.name end }
    );
    _ = try t.dir.write("data/words.lua", "return { greeting = 'hello' }");
    _ = try t.dir.write("data/local.lua", "return {}");
    try t.host.setModuleDirs(&.{ try t.dir.path("data"), t.dir.root });
    try t.host.loadFile(init_path);
    try testing.expectEqual(0, t.host.notices.items.len);
    try testing.expectEqualStrings("hello pack", t.call("greet", "{}").text);
    try t.host.loadFile(try t.dir.write("local.lua", "require('local')"));
    try testing.expectEqual(0, t.host.notices.items.len);

    // No file is not an error, and a file that fails names itself.
    try t.host.loadFile(try t.dir.path("missing.lua"));
    try testing.expectEqual(0, t.host.notices.items.len);
    try t.host.loadFile(try t.dir.write("bad.lua", "local x = require('no_such')"));
    try testing.expectStringStartsWith(t.lastNotice(), "bad.lua:1: module 'no_such' not found");
}

test "example extensions load and run their tools and hooks" {
    var t: TestHost = undefined;
    try t.init(.{});
    defer t.deinit();
    // The tests run in the root of the repository.
    try t.host.setModuleDirs(&.{"examples"});
    try t.host.loadFile("examples/init.lua");
    for (t.host.notices.items) |notice| std.debug.print("{s}\n", .{notice.text});
    try testing.expectEqual(0, t.host.notices.items.len);
    const made = t.builder.registry();
    const arena = t.dir.arena();

    // A sandbox that the user turns on, and a provider with its credential from a command.
    const settings = try t.host.readSettings(arena, .{});
    try testing.expect(settings.sandbox != null);
    try testing.expectEqualStrings("local-llm", settings.providers[0].name);
    try testing.expectStringStartsWith(settings.auth[0].command.?, "security ");

    // A tool with no arguments.
    try testing.expect(std.mem.find(u8, t.call("now", "{}").text, "T") != null);

    // A tool that keeps state between calls and shows itself in short.
    try testing.expectEqualStrings("added 1: write the docs", t.call("todo", "{\"action\":\"add\",\"text\":\"write the docs\"}").text);
    _ = t.call("todo", "{\"action\":\"add\",\"text\":\"ship it\"}");
    _ = t.call("todo", "{\"action\":\"done\",\"id\":1}");
    const listed = t.call("todo", "{\"action\":\"list\"}");
    try testing.expectEqualStrings("[x] 1 write the docs\n[ ] 2 ship it", listed.text);
    try testing.expectEqualStrings("1 open", listed.summary[0].text);
    try testing.expectEqualStrings("{\"open\":1}", listed.details_json);
    try testing.expectEqualStrings(listed.text, listed.expanded[0].text);
    try testing.expectEqualStrings("add: ship it", (try made.renderCall(arena, .{}, "todo", "{\"action\":\"add\",\"text\":\"ship it\"}")).?.summary[0].text);
    try testing.expect(t.call("todo", "{\"action\":\"done\",\"id\":9}").is_error);

    // A tool that takes the place of bash and runs the built-in one.
    try testing.expect(made.find("bash").?.previous != null);
    const failed_pipe = t.call("bash", try arena.print("{{\"command\":\"false | true\",\"timeout\":10,\"cwd\":\"{s}\"}}", .{t.dir.root}));
    try testing.expect(std.mem.find(u8, failed_pipe.text, "[exit code 1,") != null);

    // A tool that extends bash with a description that the call shows.
    try testing.expect(std.mem.find(u8, made.find("bash").?.parameters_json, "\"description\":{") != null);
    const bash_prompt = made.find("bash").?.prompt;
    try testing.expectEqualStrings("Give each bash command a short `description` for the user.", bash_prompt[bash_prompt.len - 1]);
    const described_pipe = t.call("bash", try arena.print("{{\"command\":\"false | true\",\"timeout\":10,\"cwd\":\"{s}\",\"description\":\"Fail a pipe\"}}", .{t.dir.root}));
    try testing.expect(std.mem.find(u8, described_pipe.text, "[exit code 1,") != null);
    const described = (try made.renderCall(arena, .{}, "bash", "{\"command\":\"ls\",\"description\":\"List files\"}")).?;
    try testing.expectEqualStrings("List files", try tools.content.plain(arena, described.summary));
    try testing.expectEqualStrings("$ ls", try tools.content.plain(arena, described.expanded));
    try testing.expectEqualStrings("ls", try tools.content.plain(arena, (try made.renderCall(arena, .{}, "bash", "{\"command\":\"ls\"}")).?.summary));
    try testing.expectEqual(2, made.find("bash").?.actions.len);

    // A hook that refuses a call and says why.
    const pushed = t.call("bash", try arena.print("{{\"command\":\"git push --force\",\"timeout\":10,\"cwd\":\"{s}\"}}", .{t.dir.root}));
    try testing.expect(pushed.is_error);
    try testing.expect(std.mem.find(u8, pushed.text, "push") != null);

    // A hook that hides secrets from the model.
    const leaked = t.call("bash", try arena.print("{{\"command\":\"echo token=sk-abcdefghijklmnopqrstuvwxyz\",\"timeout\":10,\"cwd\":\"{s}\"}}", .{t.dir.root}));
    try testing.expect(std.mem.find(u8, leaked.text, "sk-abc") == null);
    try testing.expect(std.mem.find(u8, leaked.text, "[redacted]") != null);

    // A hook that tells the user how long a prompt took.
    _ = made.beforeRequest(arena, .{ .sections = &.{} }, null);
    made.runEnd(t.host.sink);
    try testing.expectStringStartsWith(t.lastNotice(), "the prompt took ");
    // A footer with the cache hit rate between the usage and the model.
    try expectFooter(&t, &.{ &.{"/work"}, &.{ "↑12k ↓1.2k R8.3k $0.012 95.4%/1M", "cache 40%", "fake/model • high" } }, footer_status);

    // A widget that counts the time of the run.
    var running = footer_status;
    running.activity = .{ .text = "Working" };
    running.now_ms = 1_000_000;
    try testing.expectEqual(@as(?i64, 1_001_000), t.host.editor(arena, running).?.expires_ms);
    running.now_ms = 1_083_500;
    const timed = t.host.editor(arena, running).?;
    try testing.expectEqualStrings("  Working 1:23 ", try tools.content.plain(arena, timed.content[0][0]));
    try testing.expectEqual(@as(?i64, 1_084_000), timed.expires_ms);
    try testing.expectEqual(null, t.host.editor(arena, footer_status).?.expires_ms);
    try expectFooter(&t, &.{ &.{"/"}, &.{ "", "m" } }, .{ .model = "m", .cwd = "/" });
}

fn expectFooter(t: *TestHost, expected: []const []const []const u8, status: widgets.Status) !void {
    const arena = t.dir.arena();
    const rows = (t.host.footer(arena, status) orelse {
        std.debug.print("no footer: {s}\n", .{t.lastNotice()});
        return error.TestUnexpectedResult;
    }).content;
    try testing.expectEqual(expected.len, rows.len);
    for (expected, rows) |expected_row, row| {
        try testing.expectEqual(expected_row.len, row.len);
        for (expected_row, row) |text, segment| {
            try testing.expectEqualStrings(text, try tools.content.plain(arena, segment));
        }
    }
}

const footer_status: widgets.Status = .{
    .model = "fake/model",
    .level = .high,
    .cwd = "/work",
    .usage = .{ .input = 12_000, .output = 1_200, .cache_read = 8_300 },
    .cost = .{ .usd = 0.0123 },
    .context = .{ .tokens = 1_000_000, .window = 1_048_576 },
};

fn expectSameRows(expected: []const widgets.Row, rows: []const widgets.Row) !void {
    try testing.expectEqual(expected.len, rows.len);
    for (expected, rows) |expected_row, row| {
        try testing.expectEqual(expected_row.len, row.len);
        for (expected_row, row) |expected_segment, segment| {
            try testing.expectEqual(expected_segment.len, segment.len);
            for (expected_segment, segment) |expected_span, span| {
                try testing.expectEqualStrings(expected_span.text, span.text);
                try testing.expectEqual(expected_span.style, span.style);
            }
        }
    }
}

/// Statuses that show every part of the widgets of jig.
fn sampleStatuses() [5]widgets.Status {
    var acting = footer_status;
    acting.activity = .{ .text = "Working", .progress = 45 };
    acting.actions = &.{
        .{ .name = "bash.stop", .label = "stop", .key = "alt+x" },
        .{ .name = "bash.background", .label = "run in background" },
        .{ .name = "interrupt", .label = "interrupt", .key = "esc" },
    };
    return .{ footer_status, acting, .{ .model = "m", .cwd = "/" }, .{ .model = "m", .cwd = "/", .usage = .{ .output = 3 }, .cost = .{ .unpriced = 1 } }, .{ .model = "m", .cwd = "/home/u/src", .home = "/home/u/" } };
}

test "jig.ui.footer and jig.ui.editor start as the widgets of jig, with the same rows, segments and roles" {
    var t: TestHost = undefined;
    try t.init(.{});
    defer t.deinit();
    const arena = t.dir.arena();

    for (sampleStatuses()) |status| {
        try expectSameRows(try widgets.defaultFooter(arena, status), t.host.footer(arena, status).?.content);
        try expectSameRows(&try widgets.defaultEditor(arena, status), &t.host.editor(arena, status).?.content);
    }
    try expectFooter(&t, &.{ &.{"/work"}, &.{ "↑12k ↓1.2k R8.3k $0.012 95.4%/1M", "fake/model • high" } }, sampleStatuses()[1]);
}

test "Lua code can make the widgets of jig from what jig gives it" {
    var t: TestHost = undefined;
    try t.init(.{});
    defer t.deinit();
    try t.loadClean(
        \\local function same(a, b)
        \\  if type(a) ~= "table" or type(b) ~= "table" then return a == b end
        \\  for key, value in pairs(a) do if not same(value, b[key]) then return false end end
        \\  for key in pairs(b) do if a[key] == nil then return false end end
        \\  return true
        \\end
        \\local function tokens(count)
        \\  if count < 1000 then return tostring(count) end
        \\  local unit, suffix = 1000, "k"
        \\  if count >= 1000000 then unit, suffix = 1000000, "M" end
        \\  local whole, tenth = count // unit, count % unit * 10 // unit
        \\  if whole < 10 and tenth ~= 0 then return string.format("%d.%d%s", whole, tenth, suffix) end
        \\  return whole .. suffix
        \\end
        \\local footer, editor = jig.ui.footer, jig.ui.editor
        \\function jig.ui.footer(ctx)
        \\  local used, parts = {}, {}
        \\  local usage = ctx.usage
        \\  for _, count in ipairs({ { "↑", usage.input }, { "↓", usage.output }, { "R", usage.cache_read }, { "W", usage.cache_write } }) do
        \\    if count[2] > 0 then parts[#parts + 1] = count[1] .. tokens(count[2]) end
        \\  end
        \\  if (usage.cost or 0) > 0 then parts[#parts + 1] = string.format("$%.3f", usage.cost) .. (usage.unpriced > 0 and "+" or "") end
        \\  if #parts > 0 then used[1] = table.concat(parts, " ") end
        \\  if usage.context then
        \\    local percent = usage.context.tokens * 100 / usage.context.window
        \\    if #used > 0 then used[2] = " " end
        \\    local text = string.format("%.1f%%/%s", percent, tokens(usage.context.window))
        \\    local role = percent > 90 and "error" or percent > 70 and "warning"
        \\    used[#used + 1] = role and { text, { role = role } } or text
        \\  end
        \\  local model = ctx.thinking and ctx.model .. " • " .. ctx.thinking or ctx.model
        \\  local cwd, home = ctx.cwd, ctx.home and (ctx.home:gsub("/+$", ""))
        \\  if home and home ~= "" and (cwd == home or cwd:sub(1, #home + 1) == home .. "/") then cwd = "~" .. cwd:sub(#home + 1) end
        \\  local mine = { { { cwd } }, { used, { model } } }
        \\  assert(same(mine, footer(ctx)), jig.json.encode(mine))
        \\  return mine
        \\end
        \\function jig.ui.editor(ctx)
        \\  local hints = {}
        \\  for _, action in ipairs(ctx.actions) do
        \\    if action.key then hints[#hints + 1] = action.key .. " " .. action.label end
        \\  end
        \\  local activity = ctx.activity
        \\  local working = { "" }
        \\  if activity then
        \\    local text = activity.progress and (activity.text .. " (" .. activity.progress .. "%)") or activity.text
        \\    working = " " .. jig.ui.spinner() .. " " .. text .. " "
        \\  end
        \\  local mine = {
        \\    top = { working, { { #hints > 0 and " " .. table.concat(hints, " · ") .. " " or "", { role = "hint" } } } },
        \\    bottom = {},
        \\  }
        \\  assert(same(mine, editor(ctx)), jig.json.encode(mine))
        \\  return mine
        \\end
    );
    for (sampleStatuses()) |status| {
        const arena = t.dir.arena();
        const footer = t.host.footer(arena, status) orelse {
            std.debug.print("no footer: {s}\n", .{t.lastNotice()});
            return error.TestUnexpectedResult;
        };
        try expectSameRows(try widgets.defaultFooter(arena, status), footer.content);
        const borders = t.host.editor(arena, status) orelse {
            std.debug.print("no editor: {s}\n", .{t.lastNotice()});
            return error.TestUnexpectedResult;
        };
        try expectSameRows(&try widgets.defaultEditor(arena, status), &borders.content);
    }
}

test "spinner concatenates with text and chains into segments" {
    var t: TestHost = undefined;
    try t.init(.{});
    defer t.deinit();
    try t.loadClean(
        \\local spinner = jig.ui.spinner()
        \\assert(spinner[1]:find("\n") and spinner[2].spinner == 0.083)
        \\local segment = " " .. spinner .. " Working"
        \\assert(#segment == 3 and segment[1] == " " and segment[2] == spinner and segment[3] == " Working")
        \\local longer = (segment .. { "!", { bold = true } }) .. "?"
        \\assert(#longer == 5 and longer[4][1] == "!" and longer[5] == "?")
        \\assert(not pcall(function() return spinner .. true end))
        \\function jig.ui.editor() return { top = { longer } } end
    );
    const borders = t.host.editor(t.dir.arena(), .{ .model = "m", .cwd = "/" }).?.content;
    try testing.expectEqual(@as(usize, 5), borders[0][0].len);
    try testing.expectEqual(tools.content.default_spinner.style.spinner, borders[0][0][1].style.spinner);
    try testing.expectEqualStrings(tools.content.default_spinner.text, borders[0][0][1].text);
    try testing.expect(borders[0][0][3].style.bold);
    try testing.expectEqual(@as(usize, 0), borders[1].len);
}

test "a spinner takes its own frames and interval, which must be sound" {
    var t: TestHost = undefined;
    try t.init(.{});
    defer t.deinit();
    try t.loadClean(
        \\local spinner = jig.ui.spinner{ frames = { "a", "b" }, interval = 0.1 }
        \\assert(spinner[1] == "a\nb" and spinner[2].spinner == 0.1)
        \\assert(jig.ui.spinner{ interval = 0.5 }[1] == jig.ui.spinner()[1])
        \\for _, bad in ipairs({ { frames = {} }, { frames = { "a\nb" } }, { frames = { 1 } }, { interval = 0.01 }, { interval = "1" } }) do
        \\  assert(not pcall(jig.ui.spinner, bad))
        \\end
        \\function jig.ui.editor() return { top = { { spinner } } } end
    );
    const span = t.host.editor(t.dir.arena(), .{ .model = "m", .cwd = "/" }).?.content[0][0][0];
    try testing.expectEqualStrings("a\nb", span.text);
    try testing.expectEqual(@as(u16, 100), span.style.spinner.?.interval_ms);
}

test "an editor that fails keeps the borders and gives a notice" {
    var t: TestHost = undefined;
    try t.init(.{});
    defer t.deinit();
    const status: widgets.Status = .{ .model = "m", .cwd = "/" };
    const wrong = [_]struct { []const u8, []const u8 }{
        .{ "jig.ui.editor = 1", "jig.ui.editor must be a function" },
        .{ "function jig.ui.editor() return 'text' end", "jig.ui.editor must return a table with top and bottom" },
        .{ "function jig.ui.editor() return { top = 'text' } end", "jig.ui.editor: top must be a list of segments" },
        .{ "function jig.ui.editor() return { bottom = { { { 'a', { role = 'loud' } } } } } end", "jig.ui.editor: unknown role loud" },
        .{ "jig.ui = nil", "jig.ui must be a table" },
    };
    for (wrong) |case| {
        try t.loadClean(case[0]);
        try testing.expectEqual(null, t.host.editor(t.dir.arena(), status));
        try testing.expectStringEndsWith(t.lastNotice(), case[1]);
    }
}

const FixedUsage = struct {
    status: widgets.Status = .{ .model = "", .cwd = "" },

    fn fill(ctx: *anyopaque, _: Allocator, status: *widgets.Status) Allocator.Error!void {
        const self: *FixedUsage = @ptrCast(@alignCast(ctx));
        status.usage = self.status.usage;
        status.cost = self.status.cost;
        status.models = self.status.models;
        status.context = self.status.context;
    }
};

test "jig.usage reports session and per-model metrics and zeros before core runs" {
    var t: TestHost = undefined;
    try t.init(.{});
    defer t.deinit();
    try t.loadClean(
        \\local usage, count = jig.usage(), 0
        \\for _ in pairs(usage) do count = count + 1 end
        \\assert(count == 7 and usage.input == 0 and usage.output == 0 and usage.cache_read == 0 and usage.cache_write == 0)
        \\assert(usage.cost == 0 and usage.unpriced == 0 and next(usage.models) == nil)
    );

    var fixed: FixedUsage = .{};
    t.host.reporter = .{ .ctx = &fixed, .fill = FixedUsage.fill };
    try t.loadClean("assert(jig.usage().input == 0 and jig.usage().context == nil)");
    fixed.status.usage = .{ .input = 20, .output = 400, .cache_read = 75, .cache_write = 5 };
    fixed.status.cost = .{ .usd = 0.5, .unpriced = 1 };
    fixed.status.models = &.{
        .{ .name = "p/priced", .usage = .{ .input = 20, .output = 300, .cache_read = 75, .cache_write = 5 }, .cost = 0.5 },
        .{ .name = "p/free", .usage = .{ .output = 100 }, .cost = null },
    };
    fixed.status.context = .{ .tokens = 100, .window = 1000 };
    try t.loadClean(
        \\local usage = jig.usage()
        \\assert(usage.input == 20 and usage.output == 400 and usage.cache_read == 75 and usage.cache_write == 5)
        \\assert(usage.cost == 0.5 and usage.unpriced == 1 and usage.cache_hit == 0.75)
        \\assert(usage.context.tokens == 100 and usage.context.window == 1000)
        \\local priced, free = usage.models["p/priced"], usage.models["p/free"]
        \\assert(priced.input == 20 and priced.output == 300 and priced.cost == 0.5)
        \\assert(free.output == 100 and free.input == 0 and free.cost == nil)
    );
    fixed.status.context = null;
    fixed.status.usage = .{ .output = 3 };
    try t.loadClean("local usage = jig.usage() assert(usage.cache_hit == nil and usage.context == nil)");
}

test "jig.ui.footer builds custom footer rows and extends the default" {
    var t: TestHost = undefined;
    try t.init(.{});
    defer t.deinit();
    try t.loadClean(
        \\local default = jig.ui.footer
        \\function jig.ui.footer(ctx)
        \\  local rows = default(ctx)
        \\  table.insert(rows[1], 2, "middle")
        \\  rows[2] = { { "a", { "b", { role = "accent", bold = true } }, 3 }, ctx.cwd }
        \\  return rows
        \\end
    );
    try expectFooter(&t, &.{ &.{ "/work", "middle" }, &.{ "ab3", "/work" } }, .{ .model = "m", .cwd = "/work" });
    const rows = t.host.footer(t.dir.arena(), .{ .model = "m", .cwd = "/work" }).?.content;
    const styled = rows[1][0][1];
    try testing.expectEqual(tools.content.Role.accent, styled.style.role);
    try testing.expect(styled.style.bold and !styled.style.italic);
}

test "callbacks receive context with time, cwd, session and model" {
    var t: TestHost = undefined;
    try t.init(.{});
    defer t.deinit();
    t.host.cwd = "/work";
    t.host.session = "s1";
    const Chooser = struct {
        fn get(_: *anyopaque) Host.Selector.Current {
            return .{ .model = "cloud/big", .level = .high, .reasons = true };
        }
        fn set(_: *anyopaque, _: ?[]const u8, _: ?models.Level) Host.Selector.Error!void {}
    };
    var chooser: u8 = 0;
    t.host.selector = .{ .ctx = &chooser, .get = Chooser.get, .set = Chooser.set };
    try t.loadClean(
        \\seen = {}
        \\local function see(name, ctx)
        \\  seen[name] = string.format("%s %s %s %s %s", ctx.cwd, ctx.session, ctx.now > 1.7e9, ctx.model, ctx.thinking)
        \\end
        \\function jig.ui.footer(ctx) return { { tostring(ctx.now) .. " " .. ctx.session } } end
        \\jig.on("before_request", function(ctx) see("before_request", ctx) end)
        \\jig.on("tool_call", function(ctx) see("tool_call", ctx) end)
        \\jig.on("tool_result", function(ctx) see("tool_result", ctx) end)
        \\jig.on("run_end", function(ctx) see("run_end", ctx) end)
        \\jig.tool {
        \\  name = "clock",
        \\  execute = function(ctx) see("execute", ctx) return "ok" end,
        \\  renderresult = function(ctx, result) see("renderresult", ctx) return result.text end,
        \\}
    );
    try expectFooter(&t, &.{&.{"1700000000.5 s1"}}, .{ .model = "m", .cwd = "/", .now_ms = 1_700_000_000_500 });
    // A run has its own model, such as the model of a subagent.
    t.dir.metadata = .{ .session = "s1", .model = "local/small" };
    try testing.expectEqualStrings("ok", t.call("clock", "{}").text);
    _ = t.made.beforeRequest(t.dir.arena(), .{ .sections = &.{}, .run = .{ .model = "local/small" } }, null);
    t.made.runEnd(null);
    try t.host.vm.run(
        \\for _, name in ipairs({ "before_request", "tool_call", "tool_result", "execute" }) do
        \\  assert(seen[name] == "/work s1 true local/small nil", name .. ": " .. tostring(seen[name]))
        \\end
        \\for _, name in ipairs({ "run_end", "renderresult" }) do
        \\  assert(seen[name] == "/work s1 true cloud/big high", name .. ": " .. tostring(seen[name]))
        \\end
    , "=test");
}

test "a widget says when it expires with a second value" {
    var t: TestHost = undefined;
    try t.init(.{});
    defer t.deinit();
    try t.loadClean(
        \\local footer = jig.ui.footer
        \\function jig.ui.footer(ctx) return footer(ctx), { expires = ctx.now + 1.5 } end
        \\local editor = jig.ui.editor
        \\function jig.ui.editor(ctx) return editor(ctx), ctx.model == "bad" and { expires = "soon" } or nil end
    );
    const status: widgets.Status = .{ .model = "m", .cwd = "/", .now_ms = 1_700_000_000_000 };
    try testing.expectEqual(@as(?i64, 1_700_000_001_500), t.host.footer(t.dir.arena(), status).?.expires_ms);
    try testing.expectEqual(null, t.host.editor(t.dir.arena(), status).?.expires_ms);
    var bad = status;
    bad.model = "bad";
    try testing.expectEqual(null, t.host.editor(t.dir.arena(), bad));
    try testing.expectEqualStrings("jig.ui.editor: expires must be a number", t.lastNotice());
}

test "a footer that fails keeps the footer and gives one notice for each message" {
    var t: TestHost = undefined;
    try t.init(.{});
    defer t.deinit();
    var notices: Notices = .{};
    defer notices.deinit();
    t.host.sink = notices.sink();
    const status: widgets.Status = .{ .model = "m", .cwd = "/" };

    try t.loadClean("function jig.ui.footer() error('no footer') end");
    try testing.expectEqual(null, t.host.footer(t.dir.arena(), status));
    try testing.expectEqual(null, t.host.footer(t.dir.arena(), status));
    try testing.expectEqual(@as(usize, 1), notices.lines.items.len);
    try testing.expectStringEndsWith(notices.lines.items[0].text, "no footer");

    const wrong = [_]struct { []const u8, []const u8 }{
        .{ "jig.ui.footer = 1", "jig.ui.footer must be a function" },
        .{ "function jig.ui.footer() return 'text' end", "jig.ui.footer must return a list of rows" },
        .{ "function jig.ui.footer() return { 'text' } end", "jig.ui.footer: row 1 must be a list of segments" },
        .{ "function jig.ui.footer() return { { true } } end", "jig.ui.footer: segment 1 of row 1 must be a string or a list of spans" },
        .{ "function jig.ui.footer() return { { { { 'a', { role = 'loud' } } } } } end", "jig.ui.footer: unknown role loud" },
        .{ "function jig.ui.footer() return { { { { 'a', { colour = 'red' } } } } } end", "jig.ui.footer: a span in segment 1 of row 1 has an unknown attribute colour" },
        .{ "function jig.ui.footer() return { { { { 'a', 'bold' } } } } end", "jig.ui.footer: the attributes of a span in segment 1 of row 1 must be a table" },
        .{ "function jig.ui.footer() return { { { { text = 'a' } } } } end", "jig.ui.footer: a span in segment 1 of row 1 has no text" },
    };
    for (wrong, 2..) |case, count| {
        try t.loadClean(case[0]);
        try testing.expectEqual(null, t.host.footer(t.dir.arena(), status));
        try testing.expectEqual(count, notices.lines.items.len);
        try testing.expectStringEndsWith(notices.lines.items[count - 1].text, case[1]);
    }

    // A good footer ends it, and the same mistake is news again after it.
    try t.loadClean("function jig.ui.footer() return {} end");
    try expectFooter(&t, &.{}, status);
    try t.loadClean("jig.ui.footer = 1");
    try testing.expectEqual(null, t.host.footer(t.dir.arena(), status));
    try testing.expectEqual(wrong.len + 2, notices.lines.items.len);
}

const FakeActor = struct {
    hints: []const widgets.Hint = &.{},
    triggered: std.ArrayList(u8) = .empty,

    fn actor(self: *FakeActor) Host.Actor {
        return .{ .ctx = self, .list = list, .trigger = trigger };
    }

    fn list(ctx: *anyopaque, arena: Allocator) Allocator.Error![]const widgets.Hint {
        const self: *FakeActor = @ptrCast(@alignCast(ctx));
        return arena.dupe(widgets.Hint, self.hints);
    }

    fn trigger(ctx: *anyopaque, name: []const u8) bool {
        const self: *FakeActor = @ptrCast(@alignCast(ctx));
        for (self.hints) |hint| {
            if (!std.mem.eql(u8, hint.name, name)) continue;
            self.triggered.print(testing.allocator, "{s};", .{name}) catch {};
            return true;
        }
        return false;
    }
};

test "jig.bind, jig.unbind and jig.bindings manage key bindings" {
    var t: TestHost = undefined;
    try t.init(.{});
    defer t.deinit();
    var bindings: actions.Bindings = try .init(testing.allocator, testing.io);
    defer bindings.deinit();
    t.host.bindings = &bindings;
    const arena = t.dir.arena();
    try bindings.bindUi("tui", &.{
        .{ .name = "quit", .keys = &.{"ctrl+c"} },
        .{ .name = "clear_prompt", .keys = &.{"ctrl+c"} },
        .{ .name = "page_up", .keys = &.{"pageup"} },
    });

    try t.load(
        \\jig.bind("Ctrl+Shift+G", "bash.background")
        \\jig.bind("f5", function(_, args) jig.notify("f5 " .. args.n) end, { n = 2 })
        \\jig.unbind("ctrl+c", "tui:quit")
        \\jig.unbind("pageup")
        \\local found = {}
        \\for _, binding in ipairs(jig.bindings()) do
        \\  found[binding.key] = binding
        \\end
        \\assert(found["ctrl+shift+g"].action == "bash.background")
        \\assert(type(found["f5"].action) == "function" and found["f5"].args.n == 2)
        \\assert(found["esc"].action == "interrupt" and found["pageup"] == nil)
        \\found["f5"].action({}, { n = 1 })
    );
    try testing.expectEqualStrings("f5 1", t.lastNotice());
    try testing.expectEqualStrings("ctrl+shift+g", (try bindings.keyOf(arena, "bash.background")).?);
    try testing.expectEqual(null, try bindings.keyOf(arena, "tui:quit"));
    try testing.expectEqual(null, try bindings.keyOf(arena, "tui:page_up"));
    try testing.expectEqualStrings("ctrl+c", (try bindings.keyOf(arena, "tui:clear_prompt")).?);

    // A key runs its function through the caller, with the arguments of the binding.
    const all = try bindings.snapshot(arena);
    const f5 = for (all) |binding| {
        if (binding.action == .function) break binding;
    } else return error.TestUnexpectedResult;
    try callKey(&t, f5.action.function, f5.args_json);
    try testing.expectEqualStrings("f5 2", t.lastNotice());
}

test "jig.bind and jig.unbind report invalid arguments" {
    var t: TestHost = undefined;
    try t.init(.{});
    defer t.deinit();
    var bindings: actions.Bindings = try .init(testing.allocator, testing.io);
    defer bindings.deinit();
    t.host.bindings = &bindings;

    const wrong = [_]struct { []const u8, []const u8 }{
        .{ "jig.bind('ctrl+b>c', 'quit')", "jig.bind: cannot read the key ctrl+b>c" },
        .{ "jig.bind('f1', 3)", "jig.bind: the action must be the name of an action or a function" },
        .{ "jig.bind('f1', 'quit', 'now')", "jig.bind: args must be a table" },
        .{ "jig.unbind('hyper+x')", "jig.unbind: cannot read the key hyper+x" },
        .{ "jig.actions = {}", "jig.actions cannot be set; use jig.bind for keys" },
    };
    for (wrong) |case| {
        try t.load(case[0]);
        try testing.expectStringEndsWith(t.lastNotice(), case[1]);
    }
}

test "a function bound to a key that fails gives a notice" {
    var t: TestHost = undefined;
    try t.init(.{});
    defer t.deinit();
    var bindings: actions.Bindings = try .init(testing.allocator, testing.io);
    defer bindings.deinit();
    t.host.bindings = &bindings;
    try t.loadClean("jig.bind('f6', function() error('no luck') end)");
    const all = try bindings.snapshot(t.dir.arena());
    try callKey(&t, all[all.len - 1].action.function, "");
    try testing.expect(std.mem.find(u8, t.lastNotice(), "no luck") != null);
}

/// Runs the function `function` of a key and waits until it ended.
fn callKey(t: *TestHost, function: i32, args_json: []const u8) !void {
    var ended: Io.Event = .unset;
    const caller = t.host.caller();
    try caller.call(caller.ctx, function, args_json, endedBy(&ended));
    try ended.wait(testing.io);
}

/// Sets `event` once the work ended.
fn endedBy(event: *Io.Event) Ended {
    const Set = struct {
        fn run(ctx: *anyopaque) void {
            const set: *Io.Event = @ptrCast(@alignCast(ctx));
            set.set(testing.io);
        }
    };
    return .{ .ctx = event, .run = Set.run };
}

test "a function bound to a key runs until it is stopped" {
    var t: TestHost = undefined;
    try t.init(.{});
    defer t.deinit();
    var bindings: actions.Bindings = try .init(testing.allocator, testing.io);
    defer bindings.deinit();
    t.host.bindings = &bindings;
    t.host.cwd = t.dir.root;
    try t.loadClean("jig.bind('f8', function() assert(jig.fs.write('started', '')); while true do end end)");
    const all = try bindings.snapshot(t.dir.arena());
    var ended: Io.Event = .unset;
    const caller = t.host.caller();
    try caller.call(caller.ctx, all[all.len - 1].action.function, "", endedBy(&ended));
    try waitForFile(&t, "started");
    caller.stop(caller.ctx);
    try ended.wait(testing.io);
    try testing.expect(std.mem.find(u8, t.lastNotice(), "interrupted") != null);
}

test "the host stops the functions of keys that run when it ends" {
    var t: TestHost = undefined;
    try t.init(.{});
    var bindings: actions.Bindings = try .init(testing.allocator, testing.io);
    defer bindings.deinit();
    t.host.bindings = &bindings;
    try t.loadClean("jig.bind('f8', function() while true do end end)");
    const all = try bindings.snapshot(testing.allocator);
    defer testing.allocator.free(all);
    defer for (all) |binding| {
        testing.allocator.free(binding.args_json);
        if (binding.action == .name) testing.allocator.free(binding.action.name);
    };
    var ended: Io.Event = .unset;
    const caller = t.host.caller();
    try caller.call(caller.ctx, all[all.len - 1].action.function, "", endedBy(&ended));
    t.deinit();
    try testing.expect(ended.isSet());
}

test "a function bound to a key waits for a command while other Lua code runs" {
    var t: TestHost = undefined;
    try t.init(.{});
    defer t.deinit();
    var bindings: actions.Bindings = try .init(testing.allocator, testing.io);
    defer bindings.deinit();
    t.host.bindings = &bindings;
    var gate: CommandGate = undefined;
    try gate.init(&t);
    defer gate.deinit();
    try t.loadClean("jig.bind('f7', function() code = jig.process.run(gate).code end)");
    const all = try bindings.snapshot(t.dir.arena());
    var calling = try testing.io.concurrent(callKey, .{ &t, all[all.len - 1].action.function, "" });
    try gate.open(&t);
    try calling.await(testing.io);
    try t.loadClean("assert(code == 0)");
}

test "jig.actions lists active actions and runs them via trigger" {
    var t: TestHost = undefined;
    try t.init(.{});
    defer t.deinit();
    try t.loadClean("assert(next(jig.actions) == nil)");

    var fake: FakeActor = .{ .hints = &.{
        .{ .name = "bash.background", .label = "run in background", .key = "alt+b" },
        .{ .name = "interrupt", .label = "interrupt", .key = "esc" },
        .{ .name = "mine.go", .label = "go" },
    } };
    defer fake.triggered.deinit(testing.allocator);
    t.host.actor = fake.actor();
    try t.loadClean(
        \\local a = jig.actions
        \\assert(a.bash.background.key == "alt+b" and a.bash.background.label == "run in background")
        \\assert(a.bash.background.name == "bash.background")
        \\assert(a.interrupt.key == "esc" and a.mine.go.key == nil)
        \\assert(a.bash.stop == nil)
        \\assert(a.bash.background.trigger() == true)
        \\assert(a.interrupt.trigger() == true)
    );
    try testing.expectEqualStrings("bash.background;interrupt;", fake.triggered.items);

    // An action that ended by the time it is triggered does not run.
    try t.loadClean("local stale = jig.actions.mine.go; jig.ended = stale");
    fake.hints = fake.hints[0..2];
    try t.loadClean("assert(jig.ended.trigger() == false)");
}

/// Records the overlays that a host opens, changes and closes.
const FakeOverlayer = struct {
    lock: Io.Mutex = .init,
    arena: std.heap.ArenaAllocator = .init(testing.allocator),
    next: u32 = 1,
    opened: std.ArrayList(overlays.Overlay) = .empty,
    updated: std.ArrayList(overlays.Overlay) = .empty,
    closed: std.ArrayList(u32) = .empty,

    fn overlayer(self: *FakeOverlayer) Host.Overlayer {
        return .{ .ctx = self, .open = open, .update = update, .close = close };
    }

    fn open(ctx: *anyopaque, overlay: overlays.Overlay, _: overlays.Handler) Allocator.Error!u32 {
        const self: *FakeOverlayer = @ptrCast(@alignCast(ctx));
        self.lock.lockUncancelable(testing.io);
        defer self.lock.unlock(testing.io);
        var copy = try overlay.dupe(self.arena.allocator());
        copy.id = self.next;
        self.next += 1;
        try self.opened.append(self.arena.allocator(), copy);
        return copy.id;
    }

    fn update(ctx: *anyopaque, id: u32, overlay: overlays.Overlay) Allocator.Error!void {
        const self: *FakeOverlayer = @ptrCast(@alignCast(ctx));
        self.lock.lockUncancelable(testing.io);
        defer self.lock.unlock(testing.io);
        var copy = try overlay.dupe(self.arena.allocator());
        copy.id = id;
        try self.updated.append(self.arena.allocator(), copy);
    }

    fn close(ctx: *anyopaque, id: u32) void {
        const self: *FakeOverlayer = @ptrCast(@alignCast(ctx));
        self.lock.lockUncancelable(testing.io);
        defer self.lock.unlock(testing.io);
        self.closed.append(self.arena.allocator(), id) catch {};
    }

    fn deinit(self: *FakeOverlayer) void {
        self.arena.deinit();
        self.* = undefined;
    }

    fn last(self: *FakeOverlayer) overlays.Overlay {
        self.lock.lockUncancelable(testing.io);
        defer self.lock.unlock(testing.io);
        return self.opened.items[self.opened.items.len - 1];
    }

    fn openedCount(self: *FakeOverlayer) usize {
        self.lock.lockUncancelable(testing.io);
        defer self.lock.unlock(testing.io);
        return self.opened.items.len;
    }

    fn closedContains(self: *FakeOverlayer, id: u32) bool {
        self.lock.lockUncancelable(testing.io);
        defer self.lock.unlock(testing.io);
        return std.mem.findScalar(u32, self.closed.items, id) != null;
    }
};

/// Gives `event` to the handler of the overlays of Lua and waits until it
/// handled it.
fn deliver(t: *TestHost, event: overlays.Event) void {
    var ended: Io.Event = .unset;
    const handler = t.host.overlayHandler();
    handler.deliver(handler.ctx, event, endedBy(&ended)) catch return;
    ended.waitUncancelable(testing.io);
}

test "jig.ui.open handles overlay widget events, updates and close" {
    var t: TestHost = undefined;
    try t.init(.{});
    defer t.deinit();
    var fake: FakeOverlayer = .{};
    defer fake.deinit();
    t.host.overlayer = fake.overlayer();

    try t.loadClean(
        \\local list = jig.ui.list{ items = { "plain", { label = "rich", detail = "more", value = 42 } }, filter = true, selected = 2 }
        \\local field = jig.ui.field{ value = "start", placeholder = "type" }
        \\assert(list.kind == "list" and field.kind == "field")
        \\heard = {}
        \\overlay = jig.ui.open(jig.ui.box{ title = "Pick", jig.ui.column{ "Some text", { "styled", { role = "accent" } }, jig.ui.row{ list, field } } }, {
        \\  place = "top", width = 30, height = "50%",
        \\  on = function(_, event) heard[#heard + 1] = event end,
        \\})
        \\assert(overlay.id == 1)
    );
    const shown = fake.last();
    try testing.expectEqual(overlays.Place.top, shown.place);
    try testing.expectEqual(@as(u16, 30), shown.width.cells);
    try testing.expectEqual(@as(u8, 50), shown.height.percent);
    const kinds_shown = [_]overlays.Kind{ .box, .column, .text, .text, .row, .list, .field };
    try testing.expectEqual(kinds_shown.len, shown.nodes.len);
    for (kinds_shown, shown.nodes) |kind, node| try testing.expectEqual(kind, node.kind);
    try testing.expectEqualStrings("Pick", shown.nodes[0].title);
    try testing.expectEqual(@as(u32, 3), shown.nodes[1].children);
    try testing.expectEqualStrings("Some text", shown.nodes[2].text.text);
    try testing.expectEqual(tools.content.Role.accent, shown.nodes[3].text.runs[0].style.role);
    try testing.expectEqualStrings("more", shown.nodes[5].items[1].detail);
    try testing.expectEqual(@as(u32, 1), shown.nodes[5].selected);
    try testing.expect(shown.nodes[5].filter);
    try testing.expectEqualStrings("type", shown.nodes[6].placeholder);

    // An item gives its value, or its label; a field gives its text.
    deliver(&t, .{ .id = 1, .kind = .submit, .widget = 5, .index = 1 });
    deliver(&t, .{ .id = 1, .kind = .submit, .widget = 5, .index = 0 });
    deliver(&t, .{ .id = 1, .kind = .submit, .widget = 6, .text = "typed" });
    try t.loadClean(
        \\assert(#heard == 3)
        \\assert(heard[1].kind == "submit" and heard[1].value == 42 and heard[1].widget.kind == "list")
        \\assert(heard[2].value == "plain")
        \\assert(heard[3].value == "typed" and heard[3].overlay == overlay)
        \\overlay:update(jig.ui.list{ items = { "only" } })
    );
    try testing.expectEqual(@as(usize, 1), fake.updated.items[0].nodes.len);
    deliver(&t, .{ .id = 1, .kind = .submit, .widget = 0, .index = 0 });
    try t.loadClean("assert(heard[4].value == 'only')");

    deliver(&t, .{ .id = 1, .kind = .cancel });
    try t.loadClean("assert(heard[5].kind == 'cancel')");
    // A cancel ended it.
    deliver(&t, .{ .id = 1, .kind = .submit, .widget = 0, .index = 0 });
    try t.loadClean("assert(#heard == 5); overlay:close()");
    try testing.expectEqual(@as(usize, 0), fake.closed.items.len);

    try t.loadClean("local second = jig.ui.open('note'); second:close(); second:close()");
    try testing.expectEqualDeep(@as([]const u32, &.{2}), fake.closed.items);
}

test "the on function of an overlay waits for a command while other Lua code runs" {
    var t: TestHost = undefined;
    try t.init(.{});
    defer t.deinit();
    var fake: FakeOverlayer = .{};
    defer fake.deinit();
    t.host.overlayer = fake.overlayer();
    var gate: CommandGate = undefined;
    try gate.init(&t);
    defer gate.deinit();
    try t.loadClean(
        \\overlay = jig.ui.open("note", { on = function(_, event)
        \\  code = jig.process.run(gate).code
        \\  event.overlay:close()
        \\end })
    );
    var delivering = try testing.io.concurrent(deliver, .{ &t, overlays.Event{ .id = 1, .kind = .submit } });
    try gate.open(&t);
    delivering.await(testing.io);
    try t.loadClean("assert(code == 0)");
    try testing.expectEqualDeep(@as([]const u32, &.{1}), fake.closed.items);

    try t.loadClean(
        \\jig.process.run("rm started gate")
        \\jig.ui.confirm("Sure?", function(_, yes) answer = yes and jig.process.run(gate).code end)
    );
    const yes: overlays.Event = .{ .id = 2, .kind = .submit, .widget = 3, .index = 0 };
    var answering = try testing.io.concurrent(deliver, .{ &t, yes });
    try gate.open(&t);
    answering.await(testing.io);
    try t.loadClean("assert(answer == 0, answer)");
}

test "jig.ui.open preserves non-UTF-8 text and item values" {
    var t: TestHost = undefined;
    try t.init(.{});
    defer t.deinit();
    var fake: FakeOverlayer = .{};
    defer fake.deinit();
    t.host.overlayer = fake.overlayer();

    try t.loadClean(
        \\heard = {}
        \\jig.ui.open(jig.ui.box{ title = "t\xff", jig.ui.row{
        \\  jig.ui.list{ items = { "a\xff", { label = "b\xff", detail = "d\xff" } } },
        \\  jig.ui.field{ value = "v\xff", placeholder = "p\xff" },
        \\} }, { on = function(_, event) heard[#heard + 1] = event end })
    );
    const nodes = fake.last().nodes;
    try testing.expectEqualStrings("t\u{FFFD}", nodes[0].title);
    try testing.expectEqualStrings("a\u{FFFD}", nodes[2].items[0].label);
    try testing.expectEqualStrings("b\u{FFFD}", nodes[2].items[1].label);
    try testing.expectEqualStrings("d\u{FFFD}", nodes[2].items[1].detail);
    try testing.expectEqualStrings("v\u{FFFD}", nodes[3].value);
    try testing.expectEqualStrings("p\u{FFFD}", nodes[3].placeholder);
    deliver(&t, .{ .id = 1, .kind = .submit, .widget = 2, .index = 1 });
    try t.loadClean("assert(heard[1].value == 'b\\xff')");
}

test "a widget tree that jig cannot read is an error that says why" {
    var t: TestHost = undefined;
    try t.init(.{});
    defer t.deinit();
    var fake: FakeOverlayer = .{};
    defer fake.deinit();
    t.host.overlayer = fake.overlayer();
    const wrong = [_]struct { []const u8, []const u8 }{
        .{ "jig.ui.open({ kind = 'slider' })", "jig.ui.open: unknown kind of widget slider" },
        .{ "jig.ui.open(jig.ui.box{ 'a', 'b' })", "jig.ui.open: a box holds one widget" },
        .{ "jig.ui.open(jig.ui.list{})", "jig.ui.open: a list needs items" },
        .{ "jig.ui.open(jig.ui.list{ items = { true } })", "jig.ui.open: item 1 must be a string or a table with label" },
        .{ "jig.ui.open('a', { width = 'wide' })", "jig.ui.open: width must be a number of cells or a percent such as \"60%\"" },
        .{ "jig.ui.open('a', { place = 'left' })", "jig.ui.open: unknown place left" },
        .{ "jig.ui.open('a', { on = 1 })", "jig.ui.open: on must be a function" },
        .{ "jig.ui.open(true)", "jig.ui.open: a text must be a string, a span or a list of spans" },
    };
    for (wrong) |case| {
        try t.load(case[0]);
        if (!std.mem.endsWith(u8, t.lastNotice(), case[1])) {
            std.debug.print("got: {s}\n", .{t.lastNotice()});
            return error.TestUnexpectedResult;
        }
    }
    try testing.expectEqual(@as(usize, 0), fake.opened.items.len);
}

test "the dialogs answer through their function and close once the user submitted" {
    var t: TestHost = undefined;
    try t.init(.{});
    defer t.deinit();
    var fake: FakeOverlayer = .{};
    defer fake.deinit();
    t.host.overlayer = fake.overlayer();

    try t.loadClean(
        \\answers = {}
        \\jig.ui.select({ "a", { label = "b", value = "bee" } }, { title = "Letter" }, function(_, value) answers.select = value end)
        \\jig.ui.confirm("Sure?", function(_, yes) answers.confirm = yes end)
        \\jig.ui.ask("Name", { value = "x" }, function(_, text) answers.ask = text end)
        \\jig.ui.select({ "c" }, function(_, value) answers.cancelled = value == nil end)
        \\jig.ui.select({ "d" }, nil, function(_, value) answers.no_opts_select = value end)
        \\jig.ui.ask("Name", nil, function(_, text) answers.no_opts_ask = text end)
    );
    deliver(&t, .{ .id = 1, .kind = .submit, .widget = 1, .index = 1 });
    deliver(&t, .{ .id = 2, .kind = .submit, .widget = 3, .index = 0 });
    deliver(&t, .{ .id = 3, .kind = .submit, .widget = 1, .text = "Ann" });
    deliver(&t, .{ .id = 4, .kind = .cancel });
    try t.loadClean("assert(answers.select == 'bee' and answers.confirm == true and answers.ask == 'Ann' and answers.cancelled)");
    deliver(&t, .{ .id = 5, .kind = .submit, .widget = 1, .index = 0 });
    deliver(&t, .{ .id = 6, .kind = .submit, .widget = 1, .text = "Lee" });
    try t.loadClean("assert(answers.no_opts_select == 'd' and answers.no_opts_ask == 'Lee')");
    try testing.expectEqualDeep(@as([]const u32, &.{ 1, 2, 3, 5, 6 }), fake.closed.items);
}

test "without a core, an overlay and a dialog are cancelled at once" {
    var t: TestHost = undefined;
    try t.init(.{});
    defer t.deinit();
    try t.loadClean(
        \\local heard
        \\jig.ui.open("a", { on = function(_, event) heard = event.kind end })
        \\assert(heard == "cancel")
        \\local answer = "none"
        \\jig.ui.confirm("Sure?", function(_, yes) answer = yes end)
        \\assert(answer == false)
    );
}

test "the dialogs of jig are made of jig.ui.open and the widgets" {
    var t: TestHost = undefined;
    try t.init(.{});
    defer t.deinit();
    var fake: FakeOverlayer = .{};
    defer fake.deinit();
    t.host.overlayer = fake.overlayer();

    try t.loadClean(
        \\local ui = jig.ui
        \\local function select(items, opts, fn)
        \\  return ui.open(ui.box{ title = opts.title, ui.list{ items = items, filter = true, selected = opts.selected } }, {
        \\    on = function(_, event)
        \\      if event.kind == "submit" then event.overlay:close(); return fn(event.value) end
        \\      return fn(nil)
        \\    end,
        \\  })
        \\end
        \\local function confirm(text, fn)
        \\  return ui.open(ui.box{ ui.column{ text, ui.list{ items = { "Yes", "No" }, selected = 2 } } }, {
        \\    on = function(_, event)
        \\      if event.kind == "submit" then event.overlay:close() end
        \\      return fn(event.kind == "submit" and event.value == "Yes")
        \\    end,
        \\  })
        \\end
        \\local function ask(prompt, opts, fn)
        \\  return ui.open(ui.box{ title = prompt, ui.field{ value = opts.value, placeholder = opts.placeholder } }, {
        \\    on = function(_, event)
        \\      if event.kind == "submit" then event.overlay:close(); return fn(event.value) end
        \\      return fn(nil)
        \\    end,
        \\  })
        \\end
        \\local yes = function() end
        \\ui.select({ "a", "b" }, { title = "T", selected = 2 }, yes)
        \\select({ "a", "b" }, { title = "T", selected = 2 }, yes)
        \\ui.confirm({ "Really ", { "now", { bold = true } } }, yes)
        \\confirm({ "Really ", { "now", { bold = true } } }, yes)
        \\ui.ask("Name", { value = "v", placeholder = "p" }, yes)
        \\ask("Name", { value = "v", placeholder = "p" }, yes)
    );
    const opened = fake.opened.items;
    try testing.expectEqual(@as(usize, 6), opened.len);
    var index: usize = 0;
    while (index < opened.len) : (index += 2) {
        var mine = opened[index + 1];
        mine.id = opened[index].id;
        try testing.expectEqualDeep(opened[index], mine);
    }
    // And the trees are those that the core makes for its own dialogs.
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqualDeep(try overlays.selectNodes(arena, "T", &.{ .{ .label = "a" }, .{ .label = "b" } }, 1), opened[0].nodes);
    try testing.expectEqualDeep(try overlays.confirmNodes(arena, &.{ .{ .text = "Really " }, .{ .text = "now", .style = .{ .bold = true } } }), opened[2].nodes);
    var ask = try overlays.askNodes(arena, "Name", "v");
    @constCast(&ask[1]).placeholder = "p";
    try testing.expectEqualDeep(ask, opened[4].nodes);
}

test "tool_call hook returning a dialog awaits and applies its answer" {
    var t: TestHost = undefined;
    try t.init(.{});
    defer t.deinit();
    var fake: FakeOverlayer = .{};
    defer fake.deinit();
    t.host.overlayer = fake.overlayer();
    try t.loadClean(
        \\jig.on("tool_call", function(_, call)
        \\  return jig.ui.confirm("Run " .. call.name .. "?", function(_, yes)
        \\    if not yes then return "the user said no" end
        \\  end)
        \\end)
    );
    const Check = struct {
        fn run(host: *TestHost, out: *tools.Result) void {
            out.* = host.call("nope", "{}");
        }
    };
    var answer: tools.Result = .{ .text = "unset", .is_error = false };
    var waiting = try testing.io.concurrent(Check.run, .{ &t, &answer });
    // The hook gave up the VM while it waits, so a deliver can enter it.
    for (0..2000) |_| {
        if (fake.opened.items.len > 0) break;
        try Io.sleep(testing.io, .fromMilliseconds(1), .awake);
    }
    deliver(&t, .{ .id = 1, .kind = .cancel });
    waiting.await(testing.io);
    try testing.expectEqualStrings("the user said no", answer.text);
    try testing.expect(answer.is_error);

    var second = try testing.io.concurrent(Check.run, .{ &t, &answer });
    for (0..2000) |_| {
        if (fake.opened.items.len > 1) break;
        try Io.sleep(testing.io, .fromMilliseconds(1), .awake);
    }
    deliver(&t, .{ .id = 2, .kind = .submit, .widget = 3, .index = 0 });
    second.await(testing.io);
    // The hook let the call run, and the tool is unknown.
    try testing.expectEqualStrings("unknown tool: nope", answer.text);
}

test "a dialog that a tool_call hook waits for blocks the call once unless it gave the answer to run" {
    var t: TestHost = undefined;
    try t.init(.{});
    defer t.deinit();
    var fake: FakeOverlayer = .{};
    defer fake.deinit();
    t.host.overlayer = fake.overlayer();
    try t.loadClean(
        \\ran, answered = 0, 0
        \\jig.tool { name = "act", execute = function() ran = ran + 1 return "acted" end }
        \\jig.on("tool_call", function(_, call)
        \\  if call.args.kind == "fails" then
        \\    return jig.ui.confirm("Act?", function() answered = answered + 1 error("broken " .. call.args.key) end)
        \\  elseif call.args.kind == "bare" then
        \\    return jig.ui.confirm("Act?")
        \\  end
        \\  pending = jig.ui.confirm("Act?", function() answered = answered + 1 end)
        \\  return pending
        \\end)
    );
    const Check = struct {
        fn run(host: *TestHost, args: []const u8, out: *tools.Result) void {
            out.* = host.call("act", args);
        }
    };
    const no_answer = "the dialog ended without an answer";
    const Case = struct { args: []const u8, event: ?overlays.Event, want: []const u8, ran: u32, answered: u32 };
    const cases = [_]Case{
        // The function fails after the user said yes.
        .{ .args = "{\"kind\":\"fails\",\"key\":\"sk-1\"}", .event = .{ .id = 1, .kind = .submit, .widget = 3, .index = 0 }, .want = no_answer, .ran = 0, .answered = 1 },
        // The user or a detach cancels it, and the function gives no reason.
        .{ .args = "{}", .event = .{ .id = 2, .kind = .cancel }, .want = no_answer, .ran = 0, .answered = 2 },
        // Without a function, no is no and yes is yes.
        .{ .args = "{\"kind\":\"bare\"}", .event = .{ .id = 3, .kind = .submit, .widget = 3, .index = 1 }, .want = "the user said no", .ran = 0, .answered = 2 },
        .{ .args = "{\"kind\":\"bare\"}", .event = .{ .id = 4, .kind = .submit, .widget = 3, .index = 0 }, .want = "acted", .ran = 1, .answered = 2 },
        // Lua code closes it.
        .{ .args = "{}", .event = null, .want = no_answer, .ran = 1, .answered = 2 },
    };
    for (cases, 1..) |case, opened| {
        var answer: tools.Result = .{ .text = "unset", .is_error = false };
        var waiting = try testing.io.concurrent(Check.run, .{ &t, case.args, &answer });
        for (0..2000) |_| {
            if (fake.opened.items.len >= opened) break;
            try Io.sleep(testing.io, .fromMilliseconds(1), .awake);
        }
        try testing.expectEqual(opened, fake.opened.items.len);
        if (case.event) |event| deliver(&t, event) else try t.loadClean("pending:close()");
        // A late cancel, as when the UI detaches, finds nothing to answer.
        deliver(&t, .{ .id = @intCast(opened), .kind = .cancel });
        waiting.await(testing.io);
        try testing.expectEqualStrings(case.want, answer.text);
        try testing.expectEqual(!std.mem.eql(u8, case.want, "acted"), answer.is_error);
        const check = try t.dir.arena().print("assert(ran == {d} and answered == {d}, ran .. answered)", .{ case.ran, case.answered });
        try t.loadClean(check);
    }
    // The failed function gave one notice, without its message: it can hold the arguments.
    try testing.expectEqual(1, t.host.notices.items.len);
    try testing.expectEqualStrings("the dialog of the hook init.lua:3 failed", t.host.notices.items[0].text);
}

test "an interrupt ends the wait of a tool_call hook for its dialog and closes it" {
    var t: TestHost = undefined;
    try t.init(.{});
    defer t.deinit();
    var fake: FakeOverlayer = .{};
    defer fake.deinit();
    t.host.overlayer = fake.overlayer();
    var abort: Abort = .{};
    t.host.abort = &abort;
    try t.loadClean(
        \\jig.tool { name = "act", execute = function() return "acted" end }
        \\jig.on("tool_call", function() return jig.ui.confirm("Act?", function() end) end)
    );
    const Check = struct {
        fn run(host: *TestHost, out: *tools.Result) void {
            out.* = host.call("act", "{}");
        }
    };
    var answer: tools.Result = .{ .text = "unset", .is_error = false };
    var waiting = try testing.io.concurrent(Check.run, .{ &t, &answer });
    for (0..2000) |_| {
        if (fake.opened.items.len == 1) break;
        try Io.sleep(testing.io, .fromMilliseconds(1), .awake);
    }
    try testing.expectEqual(1, fake.opened.items.len);
    abort.set(testing.io);
    waiting.await(testing.io);
    try testing.expectEqualStrings("interrupted by the user", answer.text);
    try testing.expectEqualDeep(@as([]const u32, &.{1}), fake.closed.items);
}

test "a tool_call hook that returns a dialog that already ended blocks the call" {
    var t: TestHost = undefined;
    try t.init(.{});
    defer t.deinit();
    try t.loadClean(
        \\ran = false
        \\jig.tool { name = "act", execute = function() ran = true end }
        \\jig.on("tool_call", function(_, call)
        \\  local dialog = jig.ui.confirm("Act?", function() end)
        \\  if call.args.close then dialog:close() end
        \\  return dialog
        \\end)
    );
    // Without a UI, the dialog is cancelled at once.
    try testing.expectEqualStrings("the dialog ended without an answer", t.call("act", "{}").text);
    var fake: FakeOverlayer = .{};
    defer fake.deinit();
    t.host.overlayer = fake.overlayer();
    try testing.expectEqualStrings("the dialog ended without an answer", t.call("act", "{\"close\":true}").text);
    try t.loadClean("assert(not ran)");
}

test "a dialog that a hook cannot wait for is closed and blocks the call" {
    var t: TestHost = undefined;
    try t.init(.{});
    defer t.deinit();
    var fake: FakeOverlayer = .{};
    defer fake.deinit();
    t.host.overlayer = fake.overlayer();
    try t.loadClean(
        \\ran = false
        \\jig.tool { name = "act", execute = function() ran = true return "acted" end }
        \\jig.on("tool_call", function() return jig.ui.confirm("Act?") end)
    );
    const gpa = t.host.gpa;
    var failing: testing.FailingAllocator = .init(gpa, .{ .fail_index = 0 });
    t.host.gpa = failing.allocator();
    const blocked = t.call("act", "{}");
    t.host.gpa = gpa;
    try testing.expect(blocked.is_error);
    try testing.expectEqualStrings("out of memory", blocked.text);
    try testing.expectEqualSlices(u32, &.{1}, fake.closed.items);
    // The dialog is gone, and nothing holds the lock of the waits.
    deliver(&t, .{ .id = 1, .kind = .submit, .widget = 3, .index = 0 });
    try t.loadClean("assert(not ran)");
    try testing.expectEqual(null, t.host.awaitedBy(1));
}

test "tool_call hook catching interrupt to open a dialog closes it and blocks call" {
    for ([_][]const u8{ "", "jig.process.run('true')" }) |waits| {
        var t: TestHost = undefined;
        try t.init(.{});
        defer t.deinit();
        var fake: FakeOverlayer = .{};
        defer fake.deinit();
        t.host.overlayer = fake.overlayer();
        t.host.abort = &t.dir.abort;
        const source = try t.dir.arena().print(
            \\ran = false
            \\jig.tool {{ name = "act", execute = function() ran = true end }}
            \\jig.on("tool_call", function()
            \\  pcall(function() while true do end end)
            \\  {s}
            \\  return jig.ui.confirm("Act?")
            \\end)
        , .{waits});
        try t.loadClean(source);
        t.dir.abort.set(testing.io);
        const blocked = t.call("act", "{}");
        try testing.expectEqualStrings("not run: the hook init.lua:3 failed in tool_call", blocked.text);
        try testing.expectEqual(1, fake.opened.items.len);
        try testing.expectEqual(1, fake.closed.items.len);
        try testing.expectEqual(0, t.host.waits.count());
        t.dir.abort.reset();
        try t.loadClean("assert(not ran)");
    }
}

test "an answer that cannot be kept blocks the call" {
    var t: TestHost = undefined;
    try t.init(.{});
    defer t.deinit();
    var answered: Io.Event = .unset;
    try t.host.waits.put(t.host.gpa, 7, .{ .hook = "test", .answered = &answered });
    const gpa = t.host.gpa;
    var failing: testing.FailingAllocator = .init(gpa, .{ .fail_index = 0 });
    const Finish = struct {
        host: *Host,

        const Self = @This();

        fn body(vm: *lua.Vm, self: *Self) void {
            self.host.finishOverlay(vm.state, 7, "the reason", true);
        }
    };
    var finish: Finish = .{ .host = t.host };
    var work: Host.Job = undefined;
    work.init(t.host, .task, null);
    defer work.deinit();
    t.host.gpa = failing.allocator();
    try t.host.runBody(&work, Finish, Finish.body, &finish);
    t.host.gpa = gpa;
    try testing.expectEqualStrings("out of memory", t.host.awaitOverlay(t.dir.arena(), 7, &answered, null).?);
}

test "a canceled wait for a dialog's answer stays canceled" {
    var t: TestHost = undefined;
    try t.init(.{});
    defer t.deinit();
    t.host.abort = &t.dir.abort;
    var answered: Io.Event = .unset;
    try t.host.waits.put(t.host.gpa, 7, .{ .hook = "test", .answered = &answered });
    const Waiter = struct {
        fn run(host: *Host, answer: *Io.Event) error{Canceled}!void {
            _ = host.awaitOverlay(testing.allocator, 7, answer, host.abort);
            try testing.io.sleep(.fromSeconds(10), .awake);
        }
    };
    var waiting = try testing.io.concurrent(Waiter.run, .{ t.host, &answered });
    try testing.expectError(error.Canceled, waiting.cancel(testing.io));
    try testing.expectEqual(0, t.host.waits.count());
}

test "without memory for an overlay event, the delivery fails and the waiting hook gets a refusal" {
    var t: TestHost = undefined;
    try t.init(.{});
    defer t.deinit();
    var answered: Io.Event = .unset;
    try t.host.waits.put(t.host.gpa, 7, .{ .hook = "test", .answered = &answered });
    const gpa = t.host.gpa;
    var failing: testing.FailingAllocator = .init(gpa, .{ .fail_index = 0 });
    var ended: Io.Event = .unset;
    const handler = t.host.overlayHandler();
    t.host.gpa = failing.allocator();
    const delivered = handler.deliver(handler.ctx, .{ .id = 7, .kind = .submit }, endedBy(&ended));
    t.host.gpa = gpa;
    try testing.expectError(error.OutOfMemory, delivered);
    try testing.expect(!ended.isSet());
    try testing.expect(answered.isSet());
    try testing.expectEqualStrings("out of memory", t.host.awaitOverlay(t.dir.arena(), 7, &answered, null).?);
}

test "wrapper failing after calling wrapped tool stops without re-running" {
    var t: TestHost = undefined;
    try t.init(.{});
    defer t.deinit();
    try t.loadClean(
        \\runs = {}
        \\local function mark(name) runs[#runs + 1] = name end
        \\jig.tool { name = "act", execute = function() mark("base") return "done" end }
        \\jig.tool { name = "act", execute = function(ctx, args) mark("middle") return "(" .. ctx.tools.act.execute(args) .. ")" end }
        \\jig.tool { name = "act", execute = function(ctx, args)
        \\  mark("outer")
        \\  local text = ctx.tools.act.execute(args)
        \\  if args.fail then error("outer failed after " .. text, 0) end
        \\  return "[" .. text .. "]"
        \\end }
    );
    try testing.expectEqualStrings("[(done)]", t.call("act", "{}").text);
    try t.loadClean("assert(table.concat(runs, ' ') == 'outer middle base') runs = {}");

    const failed = t.call("act", "{\"fail\":true}");
    try testing.expect(failed.is_error);
    try testing.expectStringStartsWith(failed.text, "outer failed after (done)");
    try t.loadClean("assert(table.concat(runs, ' ') == 'outer middle base', table.concat(runs, ' '))");
}

test "the type definitions have an entry for every function of jig" {
    inline for (functions) |entry| {
        try testing.expect(std.mem.find(u8, types, "\nfunction jig." ++ entry[0] ++ "(") != null);
    }
    inline for (json_functions) |entry| {
        try testing.expect(std.mem.find(u8, types, "\nfunction jig.json." ++ entry[0] ++ "(") != null);
    }
    inline for (ui_functions) |entry| {
        try testing.expect(std.mem.find(u8, types, "\nfunction jig.ui." ++ entry[0] ++ "(") != null);
    }
    inline for (library.fs_functions) |entry| {
        try testing.expect(std.mem.find(u8, types, "\nfunction jig.fs." ++ entry[0] ++ "(") != null);
    }
    inline for (library.path_functions) |entry| {
        try testing.expect(std.mem.find(u8, types, "\nfunction jig.fs.path." ++ entry[0] ++ "(") != null);
    }
    inline for (library.process_functions) |entry| {
        try testing.expect(std.mem.find(u8, types, "\nfunction jig.process." ++ entry[0] ++ "(") != null);
    }
    inline for (library.crypto_functions) |entry| {
        try testing.expect(std.mem.find(u8, types, "\nfunction jig.crypto." ++ entry[0] ++ "(") != null);
    }
    try testing.expect(std.mem.find(u8, types, "\njig.fs = ") != null);
    try testing.expect(std.mem.find(u8, types, "\njig.fs.path = ") != null);
    try testing.expect(std.mem.find(u8, types, "\njig.process = ") != null);
    try testing.expect(std.mem.find(u8, types, "\njig.crypto = ") != null);
    try testing.expect(std.mem.find(u8, types, "\njig.json.null") != null);
    try testing.expect(std.mem.find(u8, types, "\njig.paths = ") != null);
    try testing.expect(std.mem.find(u8, types, "\njig.actions = ") != null);
    try testing.expect(std.mem.find(u8, types, "\njig.tools = ") != null);
    inline for (comptime @typeInfo(Host.Settings).@"struct".field_names) |name| {
        try testing.expect(std.mem.find(u8, types, "\njig." ++ name ++ " = ") != null);
    }

    // And the table has nothing else: the functions, `json`, `ui`, `fs`, `process`, `crypto`, `paths`, `tools`, `prompt` and the settings. `sandbox` is nil,
    // and the metatable serves `model` and `thinking`.
    var t: TestHost = undefined;
    try t.init(.{});
    defer t.deinit();
    try t.loadClean(std.fmt.comptimePrint(
        \\local count = 0
        \\for _ in pairs(jig) do count = count + 1 end
        \\assert(count == {d}, count)
        \\count = 0
        \\for _ in pairs(jig.json) do count = count + 1 end
        \\assert(count == {d}, count)
        \\count = 0
        \\for _ in pairs(jig.ui) do count = count + 1 end
        \\assert(count == {d}, count)
        \\count = 0
        \\for _ in pairs(jig.fs) do count = count + 1 end
        \\assert(count == {d}, count)
        \\count = 0
        \\for _ in pairs(jig.fs.path) do count = count + 1 end
        \\assert(count == {d}, count)
        \\count = 0
        \\for _ in pairs(jig.process) do count = count + 1 end
        \\assert(count == {d}, count)
        \\count = 0
        \\for _ in pairs(jig.crypto) do count = count + 1 end
        \\assert(count == {d}, count)
    , .{
        functions.len + 8 + comptime @typeInfo(Host.Settings).@"struct".field_names.len - 3,
        json_functions.len + 1,
        ui_functions.len,
        library.fs_functions.len + 1,
        library.path_functions.len,
        library.process_functions.len,
        library.crypto_functions.len,
    }));
}

test "Lua tool and hook participate in an agent run" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var t: TestHost = undefined;
    try t.init(.{});
    defer t.deinit();
    try t.loadClean(
        \\jig.tool { name = "add", description = "Adds.", execute = function(_, args)
        \\  jig.notify("adding")
        \\  return tostring(args.a + args.b)
        \\end }
        \\jig.on("before_request", function(_, event) table.insert(event.prompt.jig, "(lua)") end)
    );
    const made = t.builder.registry();

    var script: helpers.Scripted = .init(&.{
        .{ .calls = &.{helpers.toolCall("call-1", "add", "{\"a\":2,\"b\":3}")}, .finish = .tool_calls },
        .{ .text = &.{"five"} },
    });
    defer script.deinit();
    var log: helpers.EventLog(protocol.core.Message) = .{ .skip = helpers.isState };
    defer log.deinit();
    const model: models.Entry = .{ .name = "model", .id = "provider/model", .provider = "fake", .max_output = 0 };
    const core = try Agent.init(testing.allocator, testing.io, .{
        .environ = .empty,
        .providers = &.{.{ .name = "fake", .provider = script.asProvider() }},
        .base_prompt = "system",
        .registry = &made,
        .models = (&model)[0..1],
        .model = 0,
        .cwd = "/work",
    });
    defer core.deinit();
    t.host.sink = core.notifier();
    t.host.abort = &core.abort;
    try core.start();

    try testing.expect(core.sink().send(.{ .id = 0, .from = log.sink(), .method = .{ .attach = .{} } }));
    try testing.expect(core.sink().send(.{ .id = 1, .from = log.sink(), .method = .{ .submit = try testing.allocator.dupe(u8, "go") } }));
    try log.waitFor(.agent_end, 1);

    const first = script.requests.items[0];
    try testing.expect(std.mem.startsWith(u8, first.system, "<section name=\"jig\">\nsystem\n(lua)\n\n# tools\n\n"));
    try testing.expectEqual(6, first.tools.len);
    try testing.expectEqualStrings("add", first.tools[5]);
    const second = script.requests.items[1];
    try testing.expectEqualStrings("5", second.messages[2].tool_result.text);

    const Tag = helpers.EventLog(protocol.core.Message).Tag;
    try testing.expectEqualSlices(
        Tag,
        &.{
            .response,
            .response,
            .agent_start,
            .prompt_start,
            .tool_call,
            .tool_start,
            .notice,
            .tool_result,
            .text_delta,
            .agent_end,
        },
        try log.tags(arena),
    );
    try testing.expectEqualStrings("adding", log.events.items[6].notice.text);
    try testing.expectEqual(protocol.core.Notice.Kind.info, log.events.items[6].notice.kind);
    try testing.expect(!log.events.items[7].tool_result.is_error);
}

test "sandbox command function receives command and call, yields on wait, and stops on abandon" {
    var t: TestHost = undefined;
    try t.init(.{});
    defer t.deinit();
    const arena = t.dir.arena();
    const ready = try Io.Dir.path.join(arena, &.{ t.dir.root, "ready" });
    const go = try Io.Dir.path.join(arena, &.{ t.dir.root, "go" });
    const sleep_ready = try Io.Dir.path.join(arena, &.{ t.dir.root, "sleep_ready" });

    try t.loadClean(try arena.print(
        \\jig.ui.footer = function() return {{ {{ "alive" }} }} end
        \\jig.sandbox = {{
        \\  commands = {{
        \\    jj = function(_, run)
        \\      assert(run.command == "jj", "missing command")
        \\      if run.args[1] == "meta" then
        \\        return {{ "deny", {{ reason = run.command .. ":" .. tostring(run.call) }} }}
        \\      end
        \\      if run.args[1] == "wait" then
        \\        local cmd = 'printf x > "$1"; i=0; '
        \\          .. 'while [ ! -f "$2" ] && [ "$i" -lt 200 ]; do sleep 0.01; i=$((i+1)); done; printf ok'
        \\        local res, err = jig.process.run(
        \\          {{ "/bin/sh", "-c", cmd, "_", {f}, {f} }},
        \\          {{ timeout = 5 }}
        \\        )
        \\        if not res then return {{ "deny", {{ reason = "run failed: " .. tostring(err) }} }} end
        \\        return {{ "deny", {{ reason = res.stdout .. ":" .. tostring(run.call) }} }}
        \\      end
        \\      if run.args[1] == "sleep" then
        \\        local _, err = jig.process.run(
        \\          {{ "/bin/sh", "-c", 'printf x > "$1"; exec /bin/sleep 30', "_", {f} }},
        \\          {{ timeout = 30 }}
        \\        )
        \\        return {{ "deny", {{ reason = tostring(err) }} }}
        \\      end
        \\      return nil
        \\    end,
        \\  }},
        \\}}
    , .{ std.json.fmt(ready, .{}), std.json.fmt(go, .{}), std.json.fmt(sleep_ready, .{}) }));

    const function = (try t.host.readSettings(arena, .{})).sandbox.?.commands[0].decision.function;
    const judge = t.host.judge();
    var live: shims.Abandoned = .{};

    const with_call = (try judge.decide(
        judge.ctx,
        arena,
        function,
        .{ .command = "jj", .args = &.{"meta"}, .cwd = "/w", .call = 42 },
        &live,
    )).?;
    try testing.expectEqualStrings("jj:42", with_call.deny);
    for ([_]u64{ 0, std.math.maxInt(u64) }) |call_id| {
        const without_call = (try judge.decide(
            judge.ctx,
            arena,
            function,
            .{ .command = "jj", .args = &.{"meta"}, .cwd = "/w", .call = call_id },
            &live,
        )).?;
        try testing.expectEqualStrings("jj:nil", without_call.deny);
    }

    const waitFile = struct {
        fn wait(path: []const u8) !void {
            for (0..300) |_| {
                if (Io.Dir.cwd().access(testing.io, path, .{})) |_| return else |_| {}
                try testing.io.sleep(.fromMilliseconds(10), .awake);
            }
            return error.TestUnexpectedResult;
        }
    }.wait;

    var wait_arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer wait_arena.deinit();
    var waiting = try testing.io.concurrent(Host.judgeRun, .{
        judge.ctx,
        wait_arena.allocator(),
        function,
        shims.Check{ .command = "jj", .args = &.{"wait"}, .cwd = "/w", .call = 7 },
        &live,
    });
    try waitFile(ready);
    try testing.expect(t.host.footer(arena, .{ .model = "m", .cwd = t.dir.root }) != null);
    try Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = go, .data = "go" });
    try testing.expectEqualStrings("ok:7", (try waiting.await(testing.io)).?.deny);

    var sleep_arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer sleep_arena.deinit();
    var abandoned: shims.Abandoned = .{};
    var sleeping = try testing.io.concurrent(Host.judgeRun, .{
        judge.ctx,
        sleep_arena.allocator(),
        function,
        shims.Check{ .command = "jj", .args = &.{"sleep"}, .cwd = "/w", .call = 9 },
        &abandoned,
    });
    try waitFile(sleep_ready);
    abandoned.set(testing.io);
    try testing.expectEqual(@as(?sandbox.Decision, null), try sleeping.await(testing.io));
}

test "sandbox command function can return an overlay with or without rules and closes it on abandon" {
    var t: TestHost = undefined;
    try t.init(.{});
    defer t.deinit();
    var fake: FakeOverlayer = .{};
    defer fake.deinit();
    t.host.overlayer = fake.overlayer();
    const arena = t.dir.arena();

    try t.loadClean(
        \\jig.sandbox = {
        \\  commands = {
        \\    jj = function(_, run)
        \\      local mode = run.args[1]
        \\      if mode == "bad_rules" then
        \\        return { jig.ui.confirm("Bad?"), "not-a-table" }
        \\      end
        \\      if mode == "bad_field" then
        \\        return { jig.ui.confirm("Bad?"), { unknown_key = true } }
        \\      end
        \\      local overlay = jig.ui.select({
        \\        { label = "Allow", value = "allow" },
        \\        { label = "Deny", value = "deny" },
        \\      }, { title = "Check " .. run.command }, function(_, choice)
        \\        if choice ~= "allow" then return "denied by user" end
        \\      end)
        \\      if mode == "with_rules" then
        \\        return { overlay, { write = { allow = { "/w/.jj" } } } }
        \\      end
        \\      return overlay
        \\    end,
        \\  },
        \\}
    );

    const function = (try t.host.readSettings(arena, .{})).sandbox.?.commands[0].decision.function;
    const judge = t.host.judge();

    const RunOverlay = struct {
        fn waitForWait(host: *Host, id: u32) !void {
            for (0..500) |_| {
                host.waits_lock.lockUncancelable(testing.io);
                const waiting = host.waits.contains(id);
                host.waits_lock.unlock(testing.io);
                if (waiting) return;
                try testing.io.sleep(.fromMilliseconds(2), .awake);
            }
            return error.TestUnexpectedResult;
        }

        fn waitOpen(f: *FakeOverlayer, before: usize) !u32 {
            for (0..500) |_| {
                if (f.openedCount() > before) return f.last().id;
                try testing.io.sleep(.fromMilliseconds(2), .awake);
            }
            return error.TestUnexpectedResult;
        }

        fn ask(
            host_test: *TestHost,
            f: *FakeOverlayer,
            j: shims.Judge,
            fn_id: u32,
            mode: []const u8,
            event_kind: @FieldType(overlays.Event, "kind"),
            index: u32,
        ) !sandbox.Decision {
            var live: shims.Abandoned = .{};
            var call_arena: std.heap.ArenaAllocator = .init(testing.allocator);
            defer call_arena.deinit();
            const before = f.openedCount();
            var task = try testing.io.concurrent(Host.judgeRun, .{
                j.ctx,
                call_arena.allocator(),
                fn_id,
                shims.Check{ .command = "jj", .args = &.{mode}, .cwd = "/w" },
                &live,
            });
            const id = waitOpen(f, before) catch |err| {
                _ = try task.await(testing.io);
                return err;
            };
            deliver(host_test, .{ .id = id, .kind = event_kind, .widget = 1, .index = index });
            const decision = (try task.await(testing.io)).?;
            return switch (decision) {
                .rules => |rules| .{ .rules = .{ .write = .{ .allow = blk: {
                    const out = try host_test.dir.arena().alloc([]const u8, rules.write.allow.len);
                    for (rules.write.allow, out) |item, *dst| dst.* = try host_test.dir.arena().dupe(u8, item);
                    break :blk out;
                } } } },
                .deny => |reason| .{ .deny = try host_test.dir.arena().dupe(u8, reason) },
                else => decision,
            };
        }
    };

    const plain_ok = try RunOverlay.ask(&t, &fake, judge, function, "plain", .submit, 0);
    try testing.expectEqual(@as(usize, 0), plain_ok.rules.write.allow.len);
    const rules_ok = try RunOverlay.ask(&t, &fake, judge, function, "with_rules", .submit, 0);
    try testing.expectEqualStrings("/w/.jj", rules_ok.rules.write.allow[0]);
    const rules_deny = try RunOverlay.ask(&t, &fake, judge, function, "with_rules", .submit, 1);
    try testing.expectEqualStrings("denied by user", rules_deny.deny);
    const canceled = try RunOverlay.ask(&t, &fake, judge, function, "plain", .cancel, 0);
    try testing.expectEqualStrings("denied by user", canceled.deny);

    {
        var abandoned: shims.Abandoned = .{};
        var call_arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer call_arena.deinit();
        const before = fake.openedCount();
        var task = try testing.io.concurrent(Host.judgeRun, .{
            judge.ctx,
            call_arena.allocator(),
            function,
            shims.Check{ .command = "jj", .args = &.{"plain"}, .cwd = "/w" },
            &abandoned,
        });
        const id = RunOverlay.waitOpen(&fake, before) catch |err| {
            abandoned.set(testing.io);
            _ = try task.await(testing.io);
            return err;
        };
        try RunOverlay.waitForWait(t.host, id);
        abandoned.set(testing.io);
        try testing.expectEqual(@as(?sandbox.Decision, null), try task.await(testing.io));
        try testing.expect(fake.closedContains(id));
        try testing.expectEqual(@as(usize, 0), t.host.waits.count());
    }

    for ([_][]const u8{ "bad_rules", "bad_field" }) |mode| {
        var live: shims.Abandoned = .{};
        const notices_before = t.host.notices.items.len;
        const opened_before = fake.openedCount();
        const decision = (try judge.decide(
            judge.ctx,
            arena,
            function,
            .{ .command = "jj", .args = &.{mode}, .cwd = "/w" },
            &live,
        )).?;
        try testing.expectStringStartsWith(decision.deny, "jig.sandbox.commands.jj");
        try testing.expectEqual(notices_before + 1, t.host.notices.items.len);
        try testing.expectEqual(opened_before + 1, fake.openedCount());
        try testing.expect(fake.closedContains(fake.last().id));
        try testing.expectEqual(@as(usize, 0), t.host.waits.count());
    }
}
