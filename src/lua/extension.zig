//! The `jig` table of Lua: what `init.lua` uses to add tools, hooks and
//! settings to a core.

const std = @import("std");
const assert = std.debug.assert;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const builtin = @import("builtin");

const Latch = @import("../base/Latch.zig");
const Locked = @import("../base/locked.zig").Locked;
const owned = @import("../base/owned.zig");
const trace = @import("../base/trace.zig");
const compaction = @import("../core/compaction.zig");
const Core = @import("../core/core.zig").Core;
const Surfaces = @import("../core/core.zig").Surfaces;
const Vars = @import("../core/Vars.zig");
const agents = @import("../prompt/agents.zig");
const system_prompt = @import("../prompt/prompt.zig");
const actions = @import("../protocol/actions.zig");
const dialogs = @import("../protocol/dialog.zig");
const Ended = @import("../protocol/Ended.zig");
const meter = @import("../protocol/meter.zig");
const protocol = @import("../protocol/protocol.zig");
const ui_status = @import("../protocol/status.zig");
const protocol_testing = @import("../protocol/testing.zig");
const auth = @import("../providers/auth.zig");
const model_catalog = @import("../providers/catalog.zig");
const config = @import("../providers/config.zig");
const models = @import("../providers/models.zig");
const provider = @import("../providers/provider.zig");
const provider_testing = @import("../providers/testing.zig");
const runtime = @import("../runtime/runtime.zig");
const sandbox = @import("../sandbox/sandbox.zig");
const shims = @import("../sandbox/shims.zig");
const Journal = @import("../session/Journal.zig");
const Store = @import("../session/Store.zig");
const helpers = @import("../testing.zig");
const mcp = @import("../tools/mcp.zig");
const registry = @import("../tools/registry.zig");
const tools = @import("../tools/tools.zig");
const CallOutput = tools.CallOutput;
const WatchedCall = @import("../tools/WatchedCall.zig");
const library = @import("library.zig");
const lua = @import("lua.zig");
const c = lua.c;
const State = lua.State;
const LuaActor = @import("LuaActor.zig");
const lua_parts = @import("parts.zig");
const lua_store = @import("store.zig");
const lua_ui = @import("ui.zig");

/// The definitions of the `jig` table for the Lua language server.
pub const types = @embedFile("jig.lua");

/// The functions of the `jig` table.
pub const functions = .{
    .{ "action", registerAction },
    .{ "converter", registerConverter },
    .{ "on", on },
    .{ "emit", jigEmit },
    .{ "notify", notify },
    .{ "history", jigHistory },
    .{ "usage", usage },
    .{ "after", after },
    .{ "every", every },
};

/// The functions of the `jig.ui.surfaces` table.
pub const ui_surfaces_functions = .{
    .{ "set", uiSurfacesSet },
    .{ "get", uiSurfacesGet },
    .{ "list", uiSurfacesList },
};

/// The functions of the `jig.ui` table.
pub const ui_functions = .{
    .{ "dialog", uiDialog },
    .{ "action", uiAction },
    .{ "list", uiList },
};

/// Metatable name for UI action call handles.
const ui_call_meta = "jig.ui.call";

/// The address of this byte is the key of a call handle's private state.
var ui_call_state: u8 = 0;

/// The name of the metatable of the handle of a dialog.
const dialog_meta = "jig.dialog";

const task_meta = "jig.async.task";
/// Registry key for the `ctx.async` functions shared by every context.
var async_key: u8 = 0;

/// The name of the metatable of the handle of a timer.
const timer_meta = "jig.timer";

/// Upper bound on active timers to catch timer leaks.
pub const max_timers: u32 = 256;
/// Upper bound on a host's running `ctx.async.start` tasks.
pub const max_tasks: u32 = 256;

/// The functions of the `jig.json` table.
pub const json_functions = lua.json_functions;

/// The functions of the `jig.models` table.
pub const models_functions = .{
    .{ "text", modelsText },
    .{ "transcribe", modelsTranscribe },
    .{ "classify", modelsClassify },
    .{ "list", modelsList },
};

pub const Notice = struct {
    level: tools.Notify.Level,
    text: []const u8,
    /// Whether a script sent it with `jig.notify`.
    sent: bool = false,
};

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
    pending_tools: std.ArrayList(PendingTool) = .empty,
    /// Arena backing registered tools, hooks and callbacks for the host lifetime.
    kept: std.heap.ArenaAllocator,
    parse_refs: std.ArrayList(c_int) = .empty,
    /// Fallback arena for Lua callbacks running outside a job (e.g. finalizers during VM teardown).
    scratch: std.heap.ArenaAllocator,
    lua_actor: LuaActor,
    stage: Stage = .serving,
    /// Active fire-and-forget jobs posted to `lua_actor`.
    posted: Locked(std.DoublyLinkedList) = .init(.{}),
    /// Notices buffered before `sink` is attached.
    notices: std.ArrayList(Notice) = .empty,
    sink: ?tools.Notify = null,
    core: CoreHooks = .{},
    jobs: ?*tools.Jobs = null,
    /// Session variables exposed via `jig.vars`.
    vars: Vars,
    /// Lua registry table of open dialogs keyed by dialog ID.
    open_dialogs: c_int = c.LUA_NOREF,
    /// The handles of UI action calls that wait for results, by id.
    open_calls: c_int = c.LUA_NOREF,
    /// Pending hook waits keyed by dialog ID.
    waits: Locked(std.AutoHashMapUnmanaged(u32, Wait)) = .init(.empty),
    custom_actions: Locked(CustomActionsState) = .init(.{}),
    /// The working directory of callbacks outside an agent's run.
    cwd: []const u8 = "",
    environ: ?*const std.process.Environ.Map = null,
    read_limit: usize = library.max_read,
    /// Time between the SIGTERM and the SIGKILL of a `jig.exec` command that timed out.
    exec_grace: Io.Duration = library.default_exec_grace,
    tool_registry: ?*const registry.Registry = null,
    /// Optional clock override in Unix milliseconds (used by tests).
    now_ms: ?*const std.atomic.Value(i64) = null,
    timers: Locked(TimerState) = .init(.{}),
    next_tool_run_id: u64 = 1,
    /// Hash of the last UI option function error, or 0 after all functions succeed.
    const Running = struct {
        ctx: tools.Context,
        arena: Allocator,
        run_id: u64 = 0,
        /// The call's output accumulator. Null outside the steps of a tool call.
        written: ?*CallOutput = null,
        /// Result returned by the last `ctx.tools` call.
        last: ?tools.Result = null,
        /// Scratch arena reset on each `ctx.output` call so streaming tools do
        /// not accumulate memory in `work.scratch`.
        output_scratch: ?*std.heap.ArenaAllocator = null,
        /// Calls of `ctx.tools` with a callback.
        watched: WatchedCall.List = .{},
    };

    const Rendering = struct {
        ctx: tools.RenderContext,
    };

    const CustomActionsState = struct {
        entries: std.ArrayList(CustomAction) = .empty,
        /// Callback invoked when custom actions are registered.
        changed: ?actions.Caller.Changed = null,
    };

    const TimerState = struct {
        /// Optional monotonic clock override in nanoseconds for timers (used by tests).
        now_ns: ?*const std.atomic.Value(i64) = null,
        entries: std.ArrayList(Timer) = .empty,
        next_id: u32 = 1,
        running: u32 = 0,
        /// Number of `ctx.async.start` tasks that have not ended.
        tasks: u32 = 0,
        phase: Phase = .pending,

        const Phase = enum { pending, started, stopping };

        fn idle(self: *const TimerState) bool {
            return self.running == 0 and self.tasks == 0;
        }

        fn now(self: *const TimerState, io: Io) Io.Timestamp {
            if (self.now_ns) |clock| return .{ .nanoseconds = clock.load(.acquire) };
            return .now(io, .awake);
        }
    };

    const Timer = struct {
        id: u32,
        function: i32,
        due: Io.Timestamp,
        /// Repeat interval in nanoseconds for `jig.every`, or null for one-shot.
        interval_ns: ?i96,
        /// Agent ID for `ctx.after`, or null for agent-less `jig.after`/`jig.every`.
        agent_id: ?[]u8 = null,
        state: Phase = .armed,

        const Phase = enum {
            armed,
            running,
            /// Canceled while running; cleaned up when the posted tick finishes.
            canceling,
        };
    };

    const CustomActionParam = struct {
        param: actions.Param,
        options_ref: ?i32 = null,
    };

    const CustomAction = struct {
        name: []const u8,
        label: []const u8,
        description: []const u8,
        ui: []const []const u8 = &.{},
        hidden: bool = false,
        params: []const CustomActionParam = &.{},
        function: i32,

        fn deinit(self: CustomAction, gpa: Allocator) void {
            gpa.free(self.name);
            gpa.free(self.label);
            gpa.free(self.description);
            for (self.ui) |name| gpa.free(name);
            gpa.free(self.ui);
            for (self.params) |entry| owned.deinit(gpa, entry.param);
            gpa.free(self.params);
        }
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
        peer: ?u32 = null,
        agent: ?[]const u8 = null,
        /// Whether `agent` waits for the job to end.
        blocks_agent: bool = true,
        arg: *anyopaque = undefined,
        owned: ?*Owned = null,
        nested_seq: std.atomic.Value(u32) = .init(0),

        /// Background work that the job started. `end` stops the work and
        /// waits for it before the job's memory is freed.
        pub const Owned = struct {
            end: *const fn (work: *Owned, io: Io) void,
            next: ?*Owned = null,
        };

        pub fn own(self: *Job, work: *Owned) void {
            assert(work.next == null);
            work.next = self.owned;
            self.owned = work;
        }

        pub fn init(self: *Job, host: *Host, kind: LuaActor.Kind, abort: ?*const Latch) void {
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

        fn endOwned(self: *Job, io: Io) void {
            while (self.owned) |work| {
                self.owned = work.next;
                work.end(work, io);
            }
        }

        pub fn deinit(self: *Job) void {
            self.endOwned(self.host.io);
            self.scratch.deinit();
            self.* = undefined;
        }

        pub fn message(self: *const Job) []const u8 {
            return self.request.message() orelse "";
        }

        fn finishNothing(_: *anyopaque, _: State, _: c_int) void {}
    };

    /// The job that runs, or null while the host ends.
    pub fn job(self: *const Host) ?*Job {
        if (self.stage == .ending) return null;
        const request = self.lua_actor.root() orelse return null;
        return @fieldParentPtr("request", request);
    }

    /// Returns the currently executing request's scratch arena, or `self.scratch` during VM teardown.
    pub fn jobArena(self: *Host) Allocator {
        if (self.stage == .ending) return self.scratch.allocator();
        const request = self.lua_actor.running orelse return self.scratch.allocator();
        return request.arena;
    }

    /// Attaches background work to the currently executing request so it is
    /// stopped and joined before that request finishes.
    pub fn own(self: *Host, owned_work: *Job.Owned) void {
        const request = self.lua_actor.running orelse return;
        if (request.parent != null) {
            const task: *ChildTask = @fieldParentPtr("request", request);
            task.own(owned_work);
            return;
        }
        const work: *Job = @fieldParentPtr("request", request);
        work.own(owned_work);
        if (request.is_task) request.teardown = TaskRun.teardown;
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

    /// Runs `T` with `start`, `finish`, and optional `cleanup` on `lua_actor`.
    fn runWith(self: *Host, work: *Job, comptime T: type, ctx: *anyopaque) error{Lua}!void {
        work.request.ctx = ctx;
        work.request.start = T.start;
        work.request.finish = T.finish;
        if (@hasDecl(T, "cleanup")) work.request.cleanup = T.cleanup;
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
        if (self.job()) |work| {
            if (work.rendering) |rendering| return rendering.ctx;
            if (work.running) |running| {
                const run = running.ctx.env.metadata;
                return .{ .cwd = run.cwd orelse self.cwd, .session = run.session };
            }
        }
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
        if (work.running) |running| {
            const rt = running.ctx.runtime orelse return null;
            return (rt.tools orelse return null).find(name);
        }
        const rendering = work.rendering orelse return null;
        if (rendering.ctx.tools) |limited| return limited.find(name);
        return self.registered(name);
    }

    fn usableNamespace(self: *const Host, arena: Allocator, name: []const u8) bool {
        const work = self.job() orelse return false;
        if (work.running) |running| {
            const rt = running.ctx.runtime orelse return false;
            return (rt.tools orelse return false).hasNamespace(arena, name);
        }
        const rendering = work.rendering orelse return false;
        if (rendering.ctx.tools) |limited| return limited.hasNamespace(arena, name);
        return hasNamespace(self, name);
    }

    /// Optional callbacks into the running agent core. `CoreHooks.from` binds
    /// a live `Core`; tests fill only the callbacks they exercise.
    pub const CoreHooks = struct {
        ctx: *anyopaque = undefined,
        set_selection: ?*const fn (
            ctx: *anyopaque,
            agent: []const u8,
            model: ?[]const u8,
            level: ?protocol.Level,
        ) SelectionError!void = null,
        title: ?*const fn (ctx: *anyopaque, arena: Allocator, agent: []const u8) []const u8 = null,
        set_title: ?*const fn (ctx: *anyopaque, agent: []const u8, text: []const u8) TitleError!void = null,
        set_activity: ?*const fn (ctx: *anyopaque, agent: []const u8, text: []const u8) void = null,
        agent_var: ?*const fn (
            ctx: *anyopaque,
            arena: Allocator,
            agent: []const u8,
            name: []const u8,
        ) AgentVarError!?[]const u8 = null,
        set_agent_var: ?*const fn (
            ctx: *anyopaque,
            agent: []const u8,
            name: []const u8,
            json: ?[]const u8,
            persist: bool,
        ) AgentVarError!void = null,
        agent_vars: ?*const fn (
            ctx: *anyopaque,
            arena: Allocator,
            agent: []const u8,
        ) AgentVarError![]const u8 = null,
        chat: ?*const fn (ctx: *anyopaque, arena: Allocator, req: provider.ChatRequest) provider.ChatOutcome = null,
        transcribe: ?*const fn (
            ctx: *anyopaque,
            arena: Allocator,
            req: provider.TranscribeRequest,
        ) provider.TranscribeOutcome = null,
        classify: ?*const fn (
            ctx: *anyopaque,
            arena: Allocator,
            req: provider.ClassifyRequest,
        ) provider.ClassifyOutcome = null,
        list_models: ?*const fn (ctx: *anyopaque, arena: Allocator) Allocator.Error![]const models.Info = null,
        read_history: ?*const fn (
            ctx: *anyopaque,
            arena: Allocator,
            agent: ?[]const u8,
            query: Journal.HistoryQuery,
        ) HistoryError!?Journal.HistoryPage = null,
        read_subtree_history: ?*const fn (
            ctx: *anyopaque,
            arena: Allocator,
            agent: ?[]const u8,
            query: Journal.HistoryQuery,
            abort: ?*const Latch,
            cancel: ?*const Latch,
        ) HistoryError!?Journal.HistoryPage = null,
        list_actions: ?*const fn (
            ctx: *anyopaque,
            arena: Allocator,
            agent: []const u8,
        ) Allocator.Error![]const ui_status.Hint = null,
        trigger_action: ?*const fn (ctx: *anyopaque, agent: []const u8, name: []const u8) bool = null,
        list_calls: ?*const fn (
            ctx: *anyopaque,
            arena: Allocator,
            agent: []const u8,
        ) Allocator.Error![]const Core.RunningCall = null,
        trigger_call: ?*const fn (
            ctx: *anyopaque,
            agent: []const u8,
            call_id: []const u8,
            name: []const u8,
        ) bool = null,
        run_ui_action: ?*const fn (
            ctx: *anyopaque,
            peer: ?u32,
            ui_name: []const u8,
            action_name: []const u8,
            args_json: []const u8,
            handler: ?Core.UiResultHandler,
        ) ?Core.UiCall = null,
        cancel_ui_action: ?*const fn (ctx: *anyopaque, id: u32) void = null,
        list_uis: ?*const fn (ctx: *anyopaque, arena: Allocator) Allocator.Error![]const Core.AttachedUi = null,
        compact: ?*const fn (ctx: *anyopaque, agent: []const u8, instructions: []const u8) bool = null,
        spawn: ?*const fn (
            ctx: *anyopaque,
            arena: Allocator,
            caller: ?[]const u8,
            request: Core.SpawnRequest,
        ) Core.SpawnResult = null,
        /// Lets the agent that `spawn` started leave the tree once its work ends.
        release: ?*const fn (ctx: *anyopaque, agent: []const u8) void = null,
        send: ?*const fn (
            ctx: *anyopaque,
            arena: Allocator,
            caller: ?[]const u8,
            to: []const []const u8,
            payload: *const Core.Sending.Payload,
            interrupt: bool,
        ) tools.Result = null,
        wait: ?*const fn (
            ctx: *anyopaque,
            arena: Allocator,
            from: ?[]const u8,
            target: []const u8,
            abort: *const Latch,
            cancel: ?*const Latch,
        ) Core.WaitResult = null,
        interrupt: ?*const fn (
            ctx: *anyopaque,
            arena: Allocator,
            caller: ?[]const u8,
            target: []const u8,
            reason: ?[]const u8,
        ) tools.Result = null,
        stop: ?*const fn (
            ctx: *anyopaque,
            arena: Allocator,
            caller: ?[]const u8,
            target: []const u8,
        ) tools.Result = null,
        open_dialog: ?*const fn (
            ctx: *anyopaque,
            dialog: dialogs.Dialog,
            handler: dialogs.Handler,
        ) Allocator.Error!u32 = null,
        close_dialog: ?*const fn (ctx: *anyopaque, id: u32) void = null,
        surfaces_set: ?*const fn (
            ctx: *anyopaque,
            id: []const u8,
            spec: ?tools.Runtime.SurfaceSpec,
        ) anyerror!void = null,
        surfaces_get: ?*const fn (
            ctx: *anyopaque,
            arena: Allocator,
            id: []const u8,
        ) Allocator.Error!?tools.Runtime.Surface = null,
        surfaces_list: ?*const fn (
            ctx: *anyopaque,
            arena: Allocator,
        ) Allocator.Error![]const tools.Runtime.Surface = null,
        fill_usage: ?*const fn (
            ctx: *anyopaque,
            arena: Allocator,
            target_agent: ?[]const u8,
            status: *ui_status.Status,
            agent_only: bool,
        ) Allocator.Error!bool = null,
        list_jobs: ?*const fn (
            ctx: *anyopaque,
            arena: Allocator,
            target_agent: ?[]const u8,
            include_children: bool,
        ) Allocator.Error!?[]const tools.Jobs.Summary = null,
        get_job: ?*const fn (
            ctx: *anyopaque,
            arena: Allocator,
            id: u32,
        ) Allocator.Error!?tools.Jobs.Inspect = null,
        agent_metadata: ?*const fn (
            ctx: *anyopaque,
            arena: Allocator,
            agent: []const u8,
        ) Allocator.Error!?tools.Context.Metadata = null,
        store: ?*Store = null,

        pub const SelectionError = error{ UnknownAgent, UnknownModel, AmbiguousModel, ProviderUnavailable, NoModel };
        pub const TitleError = error{ UnknownAgent, OutOfMemory };
        pub const AgentVarError = Core.AgentVarError;
        pub const HistoryError = error{ OutOfMemory, ReadFailed, Canceled };

        pub fn from(core: *Core) CoreHooks {
            return .{
                .ctx = core,
                .set_selection = setSelection,
                .title = getTitle,
                .set_title = setTitle,
                .set_activity = setCoreActivity,
                .agent_var = getAgentVar,
                .set_agent_var = setAgentVar,
                .agent_vars = getAgentVars,
                .chat = runChat,
                .transcribe = runTranscribe,
                .classify = runClassify,
                .list_models = runListModels,
                .read_history = readHistory,
                .read_subtree_history = readSubtreeHistory,
                .list_actions = listActions,
                .trigger_action = runTriggerAction,
                .list_calls = listCalls,
                .trigger_call = runTriggerCall,
                .run_ui_action = runUiAction,
                .cancel_ui_action = cancelUiAction,
                .list_uis = listUis,
                .compact = runCompact,
                .spawn = runSpawn,
                .release = runRelease,
                .send = runSend,
                .wait = runWait,
                .interrupt = runInterrupt,
                .stop = runStop,
                .open_dialog = runOpenDialog,
                .close_dialog = closeDialog,
                .surfaces_set = surfacesSet,
                .surfaces_get = surfacesGet,
                .surfaces_list = surfacesList,
                .fill_usage = fillUsage,
                .list_jobs = listJobs,
                .get_job = getJob,
                .agent_metadata = getAgentMetadata,
                .store = &core.store,
            };
        }

        fn coreOf(ctx: *anyopaque) *Core {
            return @ptrCast(@alignCast(ctx));
        }

        fn setSelection(
            ctx: *anyopaque,
            agent: []const u8,
            model: ?[]const u8,
            level: ?protocol.Level,
        ) SelectionError!void {
            return coreOf(ctx).choose(agent, model, level);
        }

        fn getTitle(ctx: *anyopaque, arena: Allocator, agent: []const u8) []const u8 {
            return (coreOf(ctx).titleOf(agent, arena) catch null) orelse "";
        }

        fn setTitle(ctx: *anyopaque, agent: []const u8, text: []const u8) TitleError!void {
            return coreOf(ctx).setTitle(agent, text);
        }

        fn setCoreActivity(ctx: *anyopaque, agent: []const u8, text: []const u8) void {
            coreOf(ctx).setActivity(agent, text);
        }

        fn getAgentVar(
            ctx: *anyopaque,
            arena: Allocator,
            agent: []const u8,
            name: []const u8,
        ) AgentVarError!?[]const u8 {
            return coreOf(ctx).getAgentVar(arena, agent, name);
        }

        fn setAgentVar(
            ctx: *anyopaque,
            agent: []const u8,
            name: []const u8,
            json: ?[]const u8,
            persist: bool,
        ) AgentVarError!void {
            return coreOf(ctx).setAgentVarChecked(agent, name, json, persist);
        }

        fn getAgentVars(ctx: *anyopaque, arena: Allocator, agent: []const u8) AgentVarError![]const u8 {
            return coreOf(ctx).listAgentVars(arena, agent);
        }

        fn runChat(ctx: *anyopaque, arena: Allocator, req: provider.ChatRequest) provider.ChatOutcome {
            return coreOf(ctx).chat(arena, req);
        }

        fn runTranscribe(
            ctx: *anyopaque,
            arena: Allocator,
            req: provider.TranscribeRequest,
        ) provider.TranscribeOutcome {
            return coreOf(ctx).transcribe(arena, req);
        }

        fn runClassify(
            ctx: *anyopaque,
            arena: Allocator,
            req: provider.ClassifyRequest,
        ) provider.ClassifyOutcome {
            return coreOf(ctx).classify(arena, req);
        }

        fn runListModels(ctx: *anyopaque, arena: Allocator) Allocator.Error![]const models.Info {
            return coreOf(ctx).listModels(arena);
        }

        fn readHistory(
            ctx: *anyopaque,
            arena: Allocator,
            agent: ?[]const u8,
            query: Journal.HistoryQuery,
        ) HistoryError!?Journal.HistoryPage {
            return coreOf(ctx).readAgentHistoryQuery(arena, agent, query);
        }

        fn readSubtreeHistory(
            ctx: *anyopaque,
            arena: Allocator,
            agent: ?[]const u8,
            query: Journal.HistoryQuery,
            abort: ?*const Latch,
            cancel: ?*const Latch,
        ) HistoryError!?Journal.HistoryPage {
            return coreOf(ctx).readSubtreeHistory(arena, agent, query, abort, cancel);
        }

        fn listActions(ctx: *anyopaque, arena: Allocator, agent: []const u8) Allocator.Error![]const ui_status.Hint {
            return coreOf(ctx).actionList(arena, agent);
        }

        fn runTriggerAction(ctx: *anyopaque, agent: []const u8, name: []const u8) bool {
            return coreOf(ctx).trigger(agent, name);
        }

        fn listCalls(ctx: *anyopaque, arena: Allocator, agent: []const u8) Allocator.Error![]const Core.RunningCall {
            return coreOf(ctx).callList(arena, agent);
        }

        fn runTriggerCall(ctx: *anyopaque, agent: []const u8, call_id: []const u8, name: []const u8) bool {
            return coreOf(ctx).triggerCall(agent, call_id, name);
        }

        fn runUiAction(
            ctx: *anyopaque,
            peer: ?u32,
            ui_name: []const u8,
            action_name: []const u8,
            args_json: []const u8,
            handler: ?Core.UiResultHandler,
        ) ?Core.UiCall {
            return coreOf(ctx).runUiAction(peer, ui_name, action_name, args_json, handler);
        }

        fn cancelUiAction(ctx: *anyopaque, id: u32) void {
            coreOf(ctx).cancelUiAction(id);
        }

        fn listUis(ctx: *anyopaque, arena: Allocator) Allocator.Error![]const Core.AttachedUi {
            return coreOf(ctx).uiList(arena);
        }

        fn runCompact(ctx: *anyopaque, agent: []const u8, instructions: []const u8) bool {
            return coreOf(ctx).compactAgent(agent, instructions);
        }

        fn runSpawn(
            ctx: *anyopaque,
            arena: Allocator,
            agent: ?[]const u8,
            request: Core.SpawnRequest,
        ) Core.SpawnResult {
            return coreOf(ctx).spawnFrom(arena, agent, request);
        }

        fn runRelease(ctx: *anyopaque, agent: []const u8) void {
            coreOf(ctx).releaseAgent(agent);
        }

        fn runSend(
            ctx: *anyopaque,
            arena: Allocator,
            agent: ?[]const u8,
            to: []const []const u8,
            payload: *const Core.Sending.Payload,
            interrupt: bool,
        ) tools.Result {
            return coreOf(ctx).sendPayloadFrom(arena, agent, to, payload.*, interrupt, true);
        }

        fn runWait(
            ctx: *anyopaque,
            arena: Allocator,
            agent: ?[]const u8,
            target: []const u8,
            abort: *const Latch,
            cancel: ?*const Latch,
        ) Core.WaitResult {
            return coreOf(ctx).waitOutcome(arena, agent, target, abort, cancel);
        }

        fn runInterrupt(
            ctx: *anyopaque,
            arena: Allocator,
            agent: ?[]const u8,
            target: []const u8,
            reason: ?[]const u8,
        ) tools.Result {
            return coreOf(ctx).interruptFrom(arena, agent, target, reason);
        }

        fn runStop(
            ctx: *anyopaque,
            arena: Allocator,
            agent: ?[]const u8,
            target: []const u8,
        ) tools.Result {
            return coreOf(ctx).stopFrom(arena, agent, target);
        }

        fn runOpenDialog(ctx: *anyopaque, dialog: dialogs.Dialog, handler: dialogs.Handler) Allocator.Error!u32 {
            return coreOf(ctx).openDialog(dialog, handler);
        }

        fn closeDialog(ctx: *anyopaque, id: u32) void {
            coreOf(ctx).closeDialog(id);
        }

        fn surfacesSet(ctx: *anyopaque, id: []const u8, spec: ?tools.Runtime.SurfaceSpec) anyerror!void {
            if (spec) |s| {
                try coreOf(ctx).setSurface(.{
                    .id = id,
                    .agent = "",
                    .title = s.title,
                    .parts = s.parts,
                    .data = s.data,
                    .actions = s.actions,
                    .persist = s.persist,
                    .open = s.open,
                });
            } else {
                _ = try coreOf(ctx).removeSurface(id);
            }
        }

        fn surfacesGet(ctx: *anyopaque, arena: Allocator, id: []const u8) Allocator.Error!?tools.Runtime.Surface {
            return coreOf(ctx).getSurface(arena, id);
        }

        fn surfacesList(ctx: *anyopaque, arena: Allocator) Allocator.Error![]const tools.Runtime.Surface {
            return coreOf(ctx).listSurfaces(arena);
        }

        fn fillUsage(
            ctx: *anyopaque,
            arena: Allocator,
            target_agent: ?[]const u8,
            status: *ui_status.Status,
            agent_only: bool,
        ) Allocator.Error!bool {
            return coreOf(ctx).fillUsageFor(arena, target_agent, status, agent_only);
        }

        fn listJobs(
            ctx: *anyopaque,
            arena: Allocator,
            target_agent: ?[]const u8,
            include_children: bool,
        ) Allocator.Error!?[]const tools.Jobs.Summary {
            return coreOf(ctx).listJobs(arena, target_agent, include_children);
        }

        fn getJob(
            ctx: *anyopaque,
            arena: Allocator,
            id: u32,
        ) Allocator.Error!?tools.Jobs.Inspect {
            return coreOf(ctx).getJob(arena, id);
        }

        fn getAgentMetadata(
            ctx: *anyopaque,
            arena: Allocator,
            agent: []const u8,
        ) Allocator.Error!?tools.Context.Metadata {
            return coreOf(ctx).agentMetadata(arena, agent);
        }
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
            .vars = .init(gpa, io),
        };
        vm.protect(Host, setUp, self) catch return error.OutOfMemory;
        try self.lua_actor.init(io, vm, .{
            .ctx = self,
            .next_deadline = nextTimerDeadline,
            .tick = tickTimers,
        });
        errdefer self.lua_actor.deinit();
        try self.setSettings(.{});
        try builder.hook(.{ .name = "jig.prompt", .ctx = self, .step_start = addPrompt });
        try builder.hook(.{ .name = "jig.tasks", .ctx = self, .agent_stop = stopTasks });
        return self;
    }

    /// Returns `agent`'s metadata, or empty when inactive or empty.
    fn metadataOf(self: *const Host, arena: Allocator, agent: []const u8) Allocator.Error!tools.Context.Metadata {
        if (agent.len == 0) return .{};
        const get = self.core.agent_metadata orelse return .{};
        return try get(self.core.ctx, arena, agent) orelse .{};
    }

    pub fn finishInit(self: *Host, arena: Allocator, defaults: Settings) Allocator.Error!Settings {
        const builder = self.builder orelse unreachable;
        const registered_tools = builder.registry();
        try self.freezeRegistration();
        var settings = try self.readSettings(arena, defaults);
        if (settings.mcp.len == 0) return settings;

        var names: std.StringHashMapUnmanaged(void) = .empty;
        var accepted: std.ArrayList(mcp.Server) = .empty;
        for (settings.mcp) |server| {
            const name = try mcp.namespace(arena, server.name);
            const problem: []const u8 = if (name.len == 0 or name.len > 61 or name[name.len - 1] == '_' or
                std.mem.find(u8, name, "__") != null)
                "invalid tool namespace"
            else if (registered_tools.find(name) != null or registered_tools.hasNamespace(name) or
                (try names.getOrPut(arena, name)).found_existing)
                "tool or namespace already registered"
            else {
                try accepted.append(arena, server);
                continue;
            };
            try self.note(.err, "Skipping MCP server '{s}': {s} '{s}'. Please rename it in jig.mcp.", .{
                server.name, problem, name,
            });
        }
        settings.mcp = accepted.items;
        return settings;
    }

    /// Ends Lua tool and hook registration. Call before the core uses the registry.
    pub fn freezeRegistration(self: *Host) Allocator.Error!void {
        const builder = self.builder orelse return;
        self.builder = null;
        var namespaces: NamespaceConfig = .{ .host = self, .registered = builder.registry() };
        try self.runSetUp(NamespaceConfig, NamespaceConfig.apply, &namespaces);
        self.pending_tools.clearAndFree(self.gpa);
        try namespaces.outcome;
    }

    /// Sets an optional monotonic clock override in nanoseconds (used by tests).
    pub fn setTimerClock(self: *Host, clock: ?*const std.atomic.Value(i64)) void {
        const guard = self.timers.lock(self.io);
        defer guard.unlock(self.io);
        guard.value.now_ns = clock;
    }

    /// Enables timer dispatch once the host is wired to its core.
    pub fn startBackground(self: *Host) void {
        {
            const guard = self.timers.lock(self.io);
            defer guard.unlock(self.io);
            if (guard.value.phase != .pending) return;
            guard.value.phase = .started;
        }
        self.lua_actor.wake();
    }

    /// Whether no timer callback and no `ctx.async.start` task is running on
    /// this host.
    pub fn backgroundIdle(self: *Host) bool {
        const guard = self.timers.lock(self.io);
        defer guard.unlock(self.io);
        return guard.value.idle();
    }

    /// Stops all timers and `ctx.async.start` tasks. Returns whether all timer
    /// callbacks and tasks have ended.
    /// - `null`: wait until all active callbacks finish.
    /// - `.zero`: signal stop and return immediately without blocking.
    /// - positive duration: wait up to `timeout` for active callbacks to finish.
    pub fn stopBackground(self: *Host, timeout: ?Io.Duration) bool {
        {
            const guard = self.timers.lock(self.io);
            defer guard.unlock(self.io);
            guard.value.phase = .stopping;
        }
        self.stopPosted(.timer);
        self.stopPosted(.task);
        self.lua_actor.wake();
        const guard = self.timers.lock(self.io);
        defer guard.unlock(self.io);
        if (timeout) |dur| {
            if (dur.nanoseconds == 0) return guard.value.idle();
            const deadline: Io.Timeout = .toDeadline(
                .{ .duration = .{ .raw = dur, .clock = .awake } },
                self.io,
            );
            while (!guard.value.idle()) {
                guard.waitTimeout(self.io, deadline) catch |err| switch (err) {
                    error.Timeout => return guard.value.idle(),
                    error.Canceled => continue,
                };
            }
            return true;
        }
        while (!guard.value.idle()) {
            guard.waitUncancelable(self.io);
        }
        return true;
    }

    pub fn destroy(self: *Host) void {
        _ = self.stopBackground(null);
        self.stopPosted(null);
        self.lua_actor.deinit();
        self.stage = .ending;
        for (self.timers.inner.entries.items) |timer| {
            if (timer.agent_id) |id| self.gpa.free(id);
        }
        self.timers.inner.entries.deinit(self.gpa);
        var waits = self.waits.inner.valueIterator();
        while (waits.next()) |wait| if (wait.reason) |reason| self.gpa.free(reason);
        self.waits.inner.deinit(self.gpa);
        for (self.custom_actions.inner.entries.items) |entry| entry.deinit(self.gpa);
        self.custom_actions.inner.entries.deinit(self.gpa);
        self.pending_tools.deinit(self.gpa);
        self.parse_refs.deinit(self.gpa);
        self.vm.destroy();
        self.vars.deinit();
        self.kept.deinit();
        self.scratch.deinit();
        self.gpa.destroy(self);
    }

    fn registerFunctions(state: State, self: *Host, comptime funcs: anytype) void {
        inline for (funcs) |entry| {
            c.lua_pushlightuserdata(state, self);
            c.lua_pushcclosure(state, entry[1], 1);
            c.lua_setfield(state, -2, entry[0]);
        }
    }

    fn setUp(vm: *lua.Vm, self: *Host) void {
        const state = vm.state;
        c.lua_createtable(state, 0, functions.len + 1);
        registerFunctions(state, self, functions);
        c.lua_createtable(state, 0, 1);
        c.lua_createtable(state, 0, 0);
        c.lua_setfield(state, -2, "namespaces");
        c.lua_createtable(state, 0, 1);
        registerFunctions(state, self, .{.{ "__call", tool }});
        _ = c.lua_setmetatable(state, -2);
        c.lua_setfield(state, -2, "tool");
        lua.pushJsonTable(state);
        c.lua_setfield(state, -2, "json");
        c.lua_createtable(state, 0, ui_functions.len + 1);
        registerFunctions(state, self, ui_functions);
        c.lua_createtable(state, 0, ui_surfaces_functions.len);
        registerFunctions(state, self, ui_surfaces_functions);
        c.lua_setfield(state, -2, "surfaces");
        c.lua_setfield(state, -2, "ui");
        c.lua_createtable(state, 0, library.fs_functions.len + 1);
        registerFunctions(state, self, library.fs_functions);
        c.lua_createtable(state, 0, library.path_functions.len);
        registerFunctions(state, self, library.path_functions);
        c.lua_setfield(state, -2, "path");
        c.lua_setfield(state, -2, "fs");
        c.lua_pushlightuserdata(state, self);
        c.lua_pushcclosure(state, library.exec, 1);
        c.lua_setfield(state, -2, "exec");
        library.pushCryptoTable(state, &self.io);
        c.lua_setfield(state, -2, "crypto");
        library.pushTimeTable(state, &self.io, library.timeSleepHost, self);
        c.lua_setfield(state, -2, "time");
        _ = c.luaL_newmetatable(state, task_meta);
        c.lua_createtable(state, 0, 3);
        registerFunctions(state, self, .{
            .{ "wait", taskWait },
            .{ "cancel", taskCancel },
            .{ "done", taskDone },
        });
        c.lua_setfield(state, -2, "__index");
        c.lua_pushlightuserdata(state, self);
        c.lua_pushcclosure(state, taskClose, 1);
        c.lua_setfield(state, -2, "__close");
        c.lua_pushcclosure(state, taskGc, 0);
        c.lua_setfield(state, -2, "__gc");
        c.lua_settop(state, -2);
        c.lua_createtable(state, 0, 5);
        registerFunctions(state, self, .{
            .{ "start", asyncStart },
            .{ "waitany", asyncWaitAny },
        });
        c.lua_pushlightuserdata(state, self);
        c.lua_pushcclosure(state, library.timeSleepHost, 1);
        c.lua_pushlightuserdata(state, self);
        c.lua_pushcclosure(state, taskCancel, 1);
        c.lua_pushlightuserdata(state, self);
        c.lua_pushcclosure(state, taskClose, 1);
        library.installAsyncCombinators(state, "ctx.async");
        c.lua_pushnil(state);
        c.lua_setfield(state, -2, "start");
        c.lua_rawsetp(state, c.LUA_REGISTRYINDEX, &async_key);
        lua_store.pushTable(state, &self.core.store);
        c.lua_setfield(state, -2, "store");
        c.lua_createtable(state, 0, models_functions.len);
        registerFunctions(state, self, models_functions);
        c.lua_setfield(state, -2, "models");
        inline for (library.global_functions) |entry| {
            c.lua_pushlightuserdata(state, self);
            c.lua_pushcclosure(state, entry[1], 1);
            c.lua_setglobal(state, entry[0]);
        }
        if (c.lua_getglobal(state, "os") == c.LUA_TTABLE) {
            c.lua_pushlightuserdata(state, self);
            c.lua_pushcclosure(state, osGetenv, 1);
            c.lua_setfield(state, -2, "getenv");
        }
        c.lua_settop(state, -2);
        _ = c.luaL_newmetatable(state, dialog_meta);
        c.lua_createtable(state, 0, 2);
        c.lua_pushlightuserdata(state, self);
        c.lua_pushcclosure(state, dialogClose, 1);
        c.lua_setfield(state, -2, "close");
        c.lua_pushlightuserdata(state, self);
        c.lua_pushcclosure(state, dialogWait, 1);
        c.lua_setfield(state, -2, "wait");
        c.lua_setfield(state, -2, "__index");
        c.lua_settop(state, -2);
        _ = c.luaL_newmetatable(state, timer_meta);
        c.lua_createtable(state, 0, 1);
        c.lua_pushlightuserdata(state, self);
        c.lua_pushcclosure(state, timerCancel, 1);
        c.lua_setfield(state, -2, "cancel");
        c.lua_setfield(state, -2, "__index");
        c.lua_settop(state, -2);
        c.lua_createtable(state, 0, 0);
        self.open_dialogs = c.luaL_ref(state, c.LUA_REGISTRYINDEX);
        _ = c.luaL_newmetatable(state, ui_call_meta);
        c.lua_createtable(state, 0, 2);
        c.lua_pushlightuserdata(state, self);
        c.lua_pushcclosure(state, callResults, 1);
        c.lua_setfield(state, -2, "results");
        c.lua_pushlightuserdata(state, self);
        c.lua_pushcclosure(state, callCancel, 1);
        c.lua_setfield(state, -2, "cancel");
        c.lua_setfield(state, -2, "__index");
        c.lua_pushlightuserdata(state, self);
        c.lua_pushcclosure(state, callCancel, 1);
        c.lua_setfield(state, -2, "__close");
        c.lua_settop(state, -2);
        registerBeforeMeta(state, catalog_meta, catalogIndex, catalogNewIndex, catalogPairs);
        c.lua_createtable(state, 0, 0);
        self.open_calls = c.luaL_ref(state, c.LUA_REGISTRYINDEX);
        c.lua_createtable(state, 0, 0);
        c.lua_setfield(state, -2, "paths");
        library.pushPlatformTable(state);
        c.lua_setfield(state, -2, "platform");
        c.lua_createtable(state, 0, 2);
        c.lua_pushlightuserdata(state, self);
        c.lua_pushcclosure(state, jobsList, 1);
        c.lua_setfield(state, -2, "list");
        c.lua_pushlightuserdata(state, self);
        c.lua_pushcclosure(state, jobsGet, 1);
        c.lua_setfield(state, -2, "get");
        c.lua_setfield(state, -2, "jobs");
        c.lua_createtable(state, 0, 3);
        c.lua_pushlightuserdata(state, self);
        c.lua_pushcclosure(state, varsGet, 1);
        c.lua_setfield(state, -2, "get");
        c.lua_pushlightuserdata(state, self);
        c.lua_pushcclosure(state, varsSet, 1);
        c.lua_setfield(state, -2, "set");
        c.lua_pushlightuserdata(state, self);
        c.lua_pushcclosure(state, varsList, 1);
        c.lua_setfield(state, -2, "list");
        c.lua_setfield(state, -2, "vars");
        c.lua_createtable(state, 0, 0);
        c.lua_createtable(state, 0, 1);
        c.lua_pushlightuserdata(state, self);
        c.lua_pushcclosure(state, describeTool, 1);
        c.lua_setfield(state, -2, "__index");
        _ = c.lua_setmetatable(state, -2);
        c.lua_setfield(state, -2, "tools");
        c.lua_setglobal(state, "jig");
        c.lua_createtable(state, 0, 1);
        c.lua_pushlightuserdata(state, self);
        c.lua_pushcclosure(state, ctxIndex, 1);
        c.lua_setfield(state, -2, "__index");
        c.lua_setfield(state, c.LUA_REGISTRYINDEX, ctx_meta);
        initBeforeMeta(state);
        c.lua_createtable(state, 0, 0);
        c.lua_rawsetp(state, c.LUA_REGISTRYINDEX, &custom_events_key);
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
        /// The directory of the runtime state of jig and its extensions.
        state: ?[]const u8 = null,
        /// The listening Unix socket of this core.
        socket: ?[]const u8 = null,
    };

    /// Sets `jig.paths`, so that Lua code can name the places of jig.
    pub fn setPaths(self: *Host, paths: Paths) error{OutOfMemory}!void {
        var request: PathsRequest = .{ .paths = paths };
        try self.runSetUp(PathsRequest, PathsRequest.body, &request);
    }

    /// Updates a single field on `jig.paths` in place.
    pub fn setPath(self: *Host, name: [:0]const u8, path: []const u8) error{OutOfMemory}!void {
        var request: PathUpdateRequest = .{ .name = name, .path = path };
        try self.runSetUp(PathUpdateRequest, PathUpdateRequest.body, &request);
    }

    const PathsRequest = struct {
        paths: Paths,

        fn body(vm: *lua.Vm, self: *PathsRequest) void {
            const state = vm.state;
            _ = c.lua_getglobal(state, "jig");
            lua.push(state, self.paths);
            c.lua_setfield(state, -2, "paths");
            c.lua_settop(state, 0);
        }
    };

    const PathUpdateRequest = struct {
        name: [:0]const u8,
        path: []const u8,

        fn body(vm: *lua.Vm, self: *PathUpdateRequest) void {
            const state = vm.state;
            _ = c.lua_getglobal(state, "jig");
            if (c.lua_getfield(state, -1, "paths") == c.LUA_TTABLE) {
                lua.pushString(state, self.path);
                c.lua_setfield(state, -2, self.name.ptr);
            }
            c.lua_settop(state, 0);
        }
    };

    /// The files and places where every agent finds its resources.
    pub const Resources = struct {
        /// The names of context files.
        context: []const []const u8 = &.{},
        /// The places of skills, highest priority first.
        skills: []const []const u8 = &.{},
    };

    /// The settings on `jig` that the core reads after `init.lua` ran.
    pub const Settings = struct {
        resources: Resources = .{},
        /// The agents that `init.lua` set, sorted by name.
        agents: []const agents.Named = &.{},
        /// Null: no sandbox.
        sandbox: ?sandbox.Spec = null,
        providers: []const config.ProviderEntry = &.{},
        /// Where the credential of each provider comes from.
        auth: []const auth.Source = &.{},
        models: ModelsSettings = .{},
        compaction: compaction.Settings = .{},
        limits: agents.Limits = .{},
        lua: tools.lua.Limits = .{},
        /// The MCP servers, sorted by name.
        mcp: []const mcp.Server = &.{},
    };

    /// The settings of `jig.models`.
    pub const ModelsSettings = struct {
        /// Where metadata for missing model fields comes from. Null disables it.
        catalog: ?config.Catalog = config.default_models_catalog,
        /// Default transcription model selection (`nil` = auto, `false` = disabled, string = model name).
        transcription: models.DefaultModel = .auto,
    };

    /// Puts `defaults` on `jig`, so that `init.lua` can read and change them.
    pub fn setSettings(self: *Host, defaults: Settings) error{OutOfMemory}!void {
        var request: SettingsWrite = .{ .settings = defaults };
        try self.runSetUp(SettingsWrite, SettingsWrite.body, &request);
    }

    const SettingsWrite = struct {
        settings: Settings,

        fn body(vm: *lua.Vm, self: *SettingsWrite) void {
            const state = vm.state;
            _ = c.lua_getglobal(state, "jig");
            lua.push(state, self.settings.resources);
            c.lua_setfield(state, -2, "resources");
            c.lua_createtable(state, 0, 1);
            c.lua_createtable(state, 0, 0);
            c.lua_setfield(state, -2, "default");
            c.lua_setfield(state, -2, "agents");
            c.lua_createtable(state, 0, 0);
            c.lua_setfield(state, -2, "prompt");
            pushProviders(state, self.settings.providers);
            c.lua_setfield(state, -2, "providers");
            c.lua_createtable(state, 0, @intCast(self.settings.auth.len));
            for (self.settings.auth) |source| {
                lua.pushString(state, source.provider);
                lua.push(state, .{ .command = source.command, .env = source.env });
                c.lua_rawset(state, -3);
            }
            c.lua_setfield(state, -2, "auth");
            _ = c.lua_getfield(state, -1, "models");
            if (c.lua_type(state, -1) == c.LUA_TTABLE) {
                if (self.settings.models.catalog) |source| {
                    pushCatalog(state, source);
                    c.lua_setfield(state, -2, "catalog");
                } else {
                    c.lua_pushnil(state);
                    c.lua_setfield(state, -2, "catalog");
                }
                pushDefaultModel(state, "transcription", self.settings.models.transcription);
            }
            c.lua_settop(state, -2);
            lua.push(state, self.settings.compaction);
            c.lua_setfield(state, -2, "compaction");
            lua.push(state, self.settings.limits);
            c.lua_setfield(state, -2, "limits");
            lua.push(state, self.settings.lua);
            c.lua_setfield(state, -2, "lua");
            c.lua_createtable(state, 0, 0);
            c.lua_setfield(state, -2, "mcp");
            c.lua_settop(state, 0);
        }

        fn pushHeaders(state: State, headers: []const config.Header) void {
            c.lua_createtable(state, 0, @intCast(headers.len));
            for (headers) |header| {
                lua.pushString(state, header.name);
                lua.pushString(state, header.value);
                c.lua_rawset(state, -3);
            }
        }

        fn pushCatalog(state: State, source: config.Catalog) void {
            c.lua_createtable(state, 0, 3);
            setString(state, "url", source.url);
            pushHeaders(state, source.headers);
            c.lua_setfield(state, -2, "headers");
            if (source.credential) {
                c.lua_pushboolean(state, 1);
                c.lua_setfield(state, -2, "credential");
            }
            if (source.parse) |parse| {
                _ = c.lua_rawgeti(state, c.LUA_REGISTRYINDEX, parse);
                c.lua_setfield(state, -2, "parse");
            }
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
                    lua.push(state, placement);
                    c.lua_setfield(state, -2, "credential_header");
                }
                pushOptions(state, "chat_completions", entry.chat_completions);
                pushOptions(state, "responses", entry.responses);
                pushOptions(state, "anthropic", entry.anthropic);
                if (entry.cache_ttl) |ttl| {
                    lua.push(state, ttl);
                    c.lua_setfield(state, -2, "cache_ttl");
                }
                pushHeaders(state, entry.headers);
                c.lua_setfield(state, -2, "headers");
                c.lua_createtable(state, 0, @intCast(entry.models.len));
                for (entry.models) |model| {
                    lua.pushString(state, model.name);
                    pushModel(state, model);
                    c.lua_rawset(state, -3);
                }
                c.lua_setfield(state, -2, "models");
                if (entry.catalog) |source| {
                    pushCatalog(state, source);
                    c.lua_setfield(state, -2, "catalog");
                }
                c.lua_rawset(state, -3);
            }
        }

        fn pushModel(state: State, model: config.Model) void {
            lua.push(state, .{
                .id = model.id,
                .url = model.url,
                .shape = model.shape,
                .levels = model.levels,
                .context_window = model.context_window,
                .max_output = model.max_output,
                .images = model.images,
                .compaction = if (model.compaction.reserve != null or model.compaction.keep_recent != null)
                    model.compaction
                else
                    null,
                .cost = model.cost,
                .cache_ttl = model.cache_ttl,
            });
            pushOptions(state, "chat_completions", model.chat_completions);
            pushOptions(state, "responses", model.responses);
            pushOptions(state, "anthropic", model.anthropic);
        }

        /// Sets the field `name` of the table on top to `options`, unless
        /// none of its fields is set.
        fn pushOptions(state: State, comptime name: [:0]const u8, options: anytype) void {
            inline for (comptime @typeInfo(@TypeOf(options)).@"struct".field_names) |field| {
                if (@field(options, field) != null) break;
            } else return;
            lua.push(state, options);
            c.lua_setfield(state, -2, name);
        }
    };

    /// What `init.lua` made of the settings on `jig`. A value that cannot
    /// be read produces a notice and takes its default, except a sandbox, which then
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
            defer {
                for (read.providers) |entry| if (entry.catalog) |source| if (source.parse) |ref| keep(host, ref);
                if (read.models.catalog) |source| if (source.parse) |ref| keep(host, ref);
            }
            inline for (comptime @typeInfo(Settings).@"struct".field_names) |name| {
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

        fn keep(host: *Host, ref: c_int) void {
            host.parse_refs.append(host.gpa, ref) catch |err| switch (err) {
                error.OutOfMemory => {},
            };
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
                const arena = self.arena;
                field.* = switch (@TypeOf(field.*)) {
                    ?sandbox.Spec => if (self.given(state, ?SandboxFields, index)) |fields|
                        fields.spec(state, arena)
                    else
                        null,
                    []const config.ProviderEntry => providersOf(
                        state,
                        arena,
                        self.given(state, ?lua.Named(ProviderFields), index) orelse .{},
                    ),
                    []const auth.Source => sourcesOf(
                        state,
                        arena,
                        self.given(state, ?lua.Named(SourceFields), index) orelse .{},
                    ),
                    []const agents.Named => agentsOf(
                        state,
                        arena,
                        self.given(state, ?lua.Named(agents.Settings), index) orelse .{},
                    ),
                    []const mcp.Server => serversOf(
                        state,
                        arena,
                        self.given(state, ?lua.Named(ServerFields), index) orelse .{},
                    ),
                    agents.Limits => limits: {
                        const fields = self.given(state, ?LimitFields, index) orelse LimitFields{};
                        break :limits .{ .depth = fields.depth, .agents = fields.agents, .jobs = fields.jobs };
                    },
                    ModelsSettings => switch (kind) {
                        c.LUA_TNIL => .{ .catalog = null },
                        c.LUA_TTABLE => readModelsSettings(state, arena, index),
                        else => lua.raise(state, who ++ " must be a table", .{}),
                    },
                    Resources, compaction.Settings, tools.lua.Limits => |Table| self.given(
                        state,
                        ?Table,
                        index,
                    ) orelse Table{},
                    else => comptime unreachable,
                };
            }

            fn given(self: *Self, state: State, comptime T: type, index: c_int) T {
                return lua.read(state, T, self.arena, index, .{ .setting = who });
            }
        };
    }

    /// An omitted limit is unlimited.
    const LimitFields = struct { depth: ?u32 = null, agents: ?u32 = null, jobs: ?u32 = null };

    /// The rules of a sandbox or of one command in it.
    const RuleFields = struct {
        read: sandbox.Spec.Lists = .{},
        write: sandbox.Spec.Lists = .{},
        network: ?sandbox.Network = null,
        env: sandbox.Spec.Env = .{},

        fn spec(self: RuleFields) sandbox.Spec {
            return .{ .read = self.read, .write = self.write, .network = self.network, .env = self.env };
        }
    };

    const SandboxFields = struct {
        read: sandbox.Spec.Lists = .{},
        write: sandbox.Spec.Lists = .{},
        network: ?sandbox.Network = null,
        env: sandbox.Spec.Env = .{},
        commands: lua.Named(CommandDecision) = .{},

        fn spec(self: SandboxFields, state: State, arena: Allocator) sandbox.Spec {
            const commands = arena.alloc(sandbox.Command, self.commands.items.len) catch outOfMemory(state);
            for (commands, self.commands.items) |*command, item| {
                command.* = .{ .name = item.name, .decision = item.value.decision };
            }
            return .{
                .read = self.read,
                .write = self.write,
                .network = self.network,
                .env = self.env,
                .commands = commands,
            };
        }
    };

    const CommandDecision = struct {
        decision: sandbox.Decision,

        pub fn fromLua(reader: *lua.Reader, path: *const lua.Path, index: c_int) CommandDecision {
            const name = path.field.name;
            if (std.mem.findScalar(u8, name, '/') != null) {
                reader.fail("{f}: {s} is not the name of a command", .{ path.field.of.*, name });
            }
            return .{ .decision = readDecision(reader, path, index, name, true) };
        }
    };

    fn agentsOf(state: State, arena: Allocator, given: lua.Named(agents.Settings)) []const agents.Named {
        const named = arena.alloc(agents.Named, given.items.len) catch outOfMemory(state);
        for (named, given.items) |*agent, item| {
            agent.* = .{ .name = item.name, .settings = item.value };
            if (item.value.tools) |names| {
                const keys = arena.alloc([]const u8, names.len) catch outOfMemory(state);
                for (names, keys) |tool_name, *key| {
                    key.* = protocol.internalToolName(arena, tool_name) catch outOfMemory(state);
                }
                agent.settings.tools = keys;
            }
        }
        return named;
    }

    /// The decision for the command `name` at `index`, which a function of
    /// the sandbox returned when `entry` is false.
    fn readDecision(
        reader: *lua.Reader,
        path: *const lua.Path,
        index: c_int,
        name: []const u8,
        entry: bool,
    ) sandbox.Decision {
        const state = reader.state;
        const arena = reader.arena;
        switch (c.lua_type(state, index)) {
            c.LUA_TNIL => if (!entry) return .{ .rules = .{} },
            c.LUA_TSTRING => {
                const word = lua.string(state, index) orelse "";
                if (std.mem.eql(u8, word, "deny")) return .{ .deny = plainDeny(state, arena, name) };
                if (std.mem.eql(u8, word, "ask")) return .{ .ask = .{} };
            },
            c.LUA_TFUNCTION => if (entry) {
                return .{ .function = @intCast(reader.value(lua.Function, path, index).ref) };
            },
            c.LUA_TTABLE => {
                const first = if (c.lua_rawgeti(state, index, 1) == c.LUA_TSTRING)
                    lua.string(state, -1) orelse ""
                else
                    "";
                c.lua_settop(state, -2);
                const denied = std.mem.eql(u8, first, "deny");
                if (!denied and !std.mem.eql(u8, first, "ask")) {
                    return .{ .rules = reader.value(RuleFields, path, index).spec() };
                }
                const kind = c.lua_rawgeti(state, index, 2);
                defer c.lua_settop(state, -2);
                const second = c.lua_gettop(state);
                if (denied) {
                    if (kind != c.LUA_TNIL and kind != c.LUA_TTABLE) reader.fail(
                        "{f}: a deny takes a table such as {{ reason = \"...\" }} after it",
                        .{path.*},
                    );
                    const Deny = struct { reason: ?[]const u8 = null };
                    const given = reader.value(?Deny, path, second) orelse Deny{};
                    return .{ .deny = given.reason orelse plainDeny(state, arena, name) };
                }
                if (kind != c.LUA_TNIL and kind != c.LUA_TTABLE) {
                    reader.fail("{f}: an ask takes a table of rules after it", .{path.*});
                }
                const rules = reader.value(?RuleFields, path, second) orelse RuleFields{};
                return .{ .ask = rules.spec() };
            },
            else => {},
        }
        reader.mustBe(path, if (entry)
            "a table of rules, \"deny\", { \"deny\", { reason = ... } }, \"ask\", { \"ask\", rules } or a function"
        else
            "nil, a table of rules, \"deny\", { \"deny\", { reason = ... } }, \"ask\", { \"ask\", rules }, " ++
                "a dialog, or { dialog, rules }");
    }

    fn plainDeny(state: State, arena: Allocator, name: []const u8) []const u8 {
        return arena.print("the sandbox does not run {s}", .{name}) catch outOfMemory(state);
    }

    const ServerFields = struct {
        url: ?[]const u8 = null,
        headers: ?lua.Named([]const u8) = null,
        oauth: ?mcp.OAuthConfig = null,
        command: ?[]const []const u8 = null,
        env: ?lua.Named([]const u8) = null,
        cwd: ?[]const u8 = null,
        sandbox: ?ServerSandbox = null,
        tools: ?[]const []const u8 = null,
        events: ?[]const []const u8 = null,
        visibility: tools.Visibility = .lua,
        collapse: bool = true,
        description: ?[]const u8 = null,
        icon: ?[]const u8 = null,

        pub fn check(self: ServerFields) ?[]const u8 {
            if (self.url != null and self.command != null) return "give either url or command, not both";
            if (self.command) |command| {
                if (command.len == 0) return "command must not be empty";
                if (self.headers != null or self.oauth != null) {
                    return "headers and oauth apply only to HTTP MCP servers";
                }
            } else if (self.url == null) {
                return "a url or command is required";
            } else if (self.env != null or self.cwd != null or self.sandbox != null) {
                return "env, cwd, and sandbox apply only to stdio MCP servers";
            }
            return null;
        }
    };

    const ServerSandbox = struct {
        mode: mcp.SandboxMode,

        pub fn fromLua(reader: *lua.Reader, path: *const lua.Path, index: c_int) ServerSandbox {
            return .{ .mode = switch (c.lua_type(reader.state, index)) {
                c.LUA_TBOOLEAN => if (reader.value(bool, path, index)) .inherit else .disabled,
                c.LUA_TTABLE => .{ .rules = reader.value(RuleFields, path, index).spec() },
                else => reader.mustBe(path, "a boolean or a table of sandbox rules"),
            } };
        }
    };

    fn serversOf(state: State, arena: Allocator, given: lua.Named(ServerFields)) []const mcp.Server {
        const servers = arena.alloc(mcp.Server, given.items.len) catch outOfMemory(state);
        for (servers, given.items) |*server, item| {
            const fields = item.value;
            server.* = .{
                .name = item.name,
                .transport = if (fields.command) |command| .{ .stdio = .{
                    .command = command,
                    .env = headersOf(state, arena, fields.env orelse .{}),
                    .cwd = fields.cwd,
                    .sandbox = if (fields.sandbox) |given_sandbox| given_sandbox.mode else .inherit,
                } } else .{ .http = .{
                    .url = fields.url orelse "",
                    .headers = headersOf(state, arena, fields.headers orelse .{}),
                    .oauth = fields.oauth orelse .{},
                } },
                .tools = fields.tools,
                .events = fields.events,
                .visibility = fields.visibility,
                .collapse = fields.collapse,
                .description = fields.description,
                .icon = fields.icon,
            };
        }
        return servers;
    }

    const ProviderFields = struct {
        shape: models.Shape = .chat_completions,
        url: []const u8,
        session_header: ?[]const u8 = null,
        headers: lua.Named([]const u8) = .{},
        credential_header: ?models.CredentialHeader = null,
        chat_completions: models.ChatCompletionsOptions = .{},
        responses: models.ResponsesOptions = .{},
        anthropic: models.AnthropicOptions = .{},
        cache_ttl: ?u32 = null,
        models: lua.Named(ModelFields) = .{},
        catalog: ?CatalogFields = null,
    };

    fn providersOf(
        state: State,
        arena: Allocator,
        given: lua.Named(ProviderFields),
    ) []const config.ProviderEntry {
        const providers = arena.alloc(config.ProviderEntry, given.items.len) catch outOfMemory(state);
        for (providers, given.items) |*entry, item| {
            const fields = item.value;
            entry.* = .{
                .name = item.name,
                .shape = fields.shape,
                .url = fields.url,
                .session_header = fields.session_header,
                .headers = headersOf(state, arena, fields.headers),
                .credential_header = fields.credential_header,
                .chat_completions = fields.chat_completions,
                .responses = fields.responses,
                .anthropic = fields.anthropic,
                .cache_ttl = fields.cache_ttl,
                .models = modelsOf(state, arena, fields.models),
                .catalog = if (fields.catalog) |source| source.catalog(state, arena) else null,
            };
        }
        return providers;
    }

    const ModelFields = struct {
        id: ?[]const u8 = null,
        url: ?[]const u8 = null,
        shape: ?models.Shape = null,
        chat_completions: models.ChatCompletionsOptions = .{},
        responses: models.ResponsesOptions = .{},
        anthropic: models.AnthropicOptions = .{},
        levels: config.Levels = .{},
        context_window: u32 = 0,
        max_output: ?u32 = null,
        compaction: models.CompactionLimits = .{},
        cost: ?meter.Cost = null,
        cache_ttl: ?u32 = null,
        images: bool = false,
    };

    fn modelsOf(state: State, arena: Allocator, given: lua.Named(ModelFields)) []const config.Model {
        const list = arena.alloc(config.Model, given.items.len) catch outOfMemory(state);
        for (list, given.items) |*model, item| {
            const fields = item.value;
            model.* = .{
                .name = item.name,
                .id = fields.id orelse item.name,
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
                .cache_ttl = fields.cache_ttl,
                .images = fields.images,
            };
        }
        return list;
    }

    const CatalogFields = struct {
        url: []const u8,
        headers: lua.Named([]const u8) = .{},
        credential: bool = false,
        parse: ?lua.Function = null,

        fn catalog(self: CatalogFields, state: State, arena: Allocator) config.Catalog {
            return .{
                .url = self.url,
                .headers = headersOf(state, arena, self.headers),
                .credential = self.credential,
                .parse = if (self.parse) |function| function.ref else null,
            };
        }
    };

    /// Reads the settings of `jig.models` at `index`. The table also holds
    /// functions, so an unknown field is not an error.
    fn readModelsSettings(state: State, arena: Allocator, index: c_int) ModelsSettings {
        _ = c.lua_getfield(state, index, "transcription");
        const transcription = lua.read(state, ?ModelChoice, arena, -1, .{ .setting = "jig.models.transcription" });
        _ = c.lua_getfield(state, index, "catalog");
        const source = lua.read(state, ?CatalogFields, arena, -1, .{ .setting = "jig.models.catalog" });
        c.lua_settop(state, index);
        return .{
            .catalog = if (source) |fields| fields.catalog(state, arena) else null,
            .transcription = if (transcription) |choice| choice.model else .auto,
        };
    }

    const ModelChoice = struct {
        model: models.DefaultModel,

        pub fn fromLua(reader: *lua.Reader, path: *const lua.Path, index: c_int) ModelChoice {
            const kind = c.lua_type(reader.state, index);
            if (kind == c.LUA_TBOOLEAN and !reader.value(bool, path, index)) return .{ .model = .disabled };
            const name = if (kind == c.LUA_TSTRING) reader.value([]const u8, path, index) else "";
            if (name.len == 0) reader.mustBe(path, "a non-empty string, false, or nil");
            return .{ .model = .{ .named = name } };
        }
    };

    fn pushDefaultModel(state: State, name: [:0]const u8, value: models.DefaultModel) void {
        switch (value) {
            .auto => c.lua_pushnil(state),
            .disabled => c.lua_pushboolean(state, 0),
            .named => |text| lua.pushString(state, text),
        }
        c.lua_setfield(state, -2, name);
    }

    fn headersOf(state: State, arena: Allocator, given: lua.Named([]const u8)) []const config.Header {
        const headers = arena.alloc(config.Header, given.items.len) catch outOfMemory(state);
        for (headers, given.items) |*header, item| header.* = .{ .name = item.name, .value = item.value };
        return headers;
    }

    pub fn parseCatalog(
        self: *Host,
        arena: Allocator,
        function: i32,
        body: []const u8,
        global_meta: ?model_catalog.Metadata,
        reason: *[]const u8,
    ) error{ Invalid, OutOfMemory }![]const config.Model {
        const span = trace.begin("lua.catalog");
        defer span.end();
        if (depth(body) > max_catalog_depth) {
            reason.* = std.fmt.comptimePrint("it is nested deeper than {d} levels", .{max_catalog_depth});
            return error.Invalid;
        }
        var scratch: std.heap.ArenaAllocator = .init(self.gpa);
        defer scratch.deinit();
        const value = std.json.parseFromSliceLeaky(
            std.json.Value,
            scratch.allocator(),
            body,
            .{},
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                reason.* = "it is not JSON";
                return error.Invalid;
            },
        };
        var run: CatalogRun = .{
            .arena = arena,
            .function = function,
            .value = value,
            .global_meta = global_meta,
        };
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

    const catalog_meta = "jig.model_catalog";

    const CatalogView = struct {
        meta: ?model_catalog.Metadata,
    };

    const CatalogRun = struct {
        arena: Allocator,
        function: i32,
        value: std.json.Value,
        global_meta: ?model_catalog.Metadata = null,
        models: []const config.Model = &.{},

        fn body(vm: *lua.Vm, self: *CatalogRun) void {
            const state = vm.state;
            _ = c.lua_rawgeti(state, c.LUA_REGISTRYINDEX, self.function);
            lua.pushJson(state, self.value);
            var view: ?*CatalogView = null;
            const nargs: c_int = if (self.global_meta) |meta| blk: {
                const raw = c.lua_newuserdatauv(state, @sizeOf(CatalogView), 0) orelse outOfMemory(state);
                const ptr: *CatalogView = @ptrCast(@alignCast(raw));
                ptr.* = .{ .meta = meta };
                _ = c.luaL_setmetatable(state, catalog_meta);
                view = ptr;
                break :blk 2;
            } else 1;
            defer if (view) |ptr| {
                ptr.meta = null;
            };
            if (c.lua_pcallk(state, nargs, 1, 0, 0, null) != c.LUA_OK) {
                lua.raise(state, "catalog.parse: {s}", .{lua.string(state, -1) orelse "an error that is no text"});
            }
            const Models = lua.Named(ModelFields);
            const path: lua.Path = .{ .setting = "catalog.parse()" };
            self.models = modelsOf(state, self.arena, lua.read(state, Models, self.arena, -1, path));
        }
    };

    fn checkCatalogView(state: State) model_catalog.Metadata {
        const raw = c.luaL_checkudata(state, 1, catalog_meta) orelse lua.raise(state, "expected model catalog", .{});
        const view: *CatalogView = @ptrCast(@alignCast(raw));
        return view.meta orelse lua.raise(state, "model catalog is only valid during catalog.parse", .{});
    }

    fn catalogIndex(state_or_null: ?State) callconv(.c) c_int {
        const state = state_or_null orelse return 0;
        const meta = checkCatalogView(state);
        const provider_name = lua.string(state, 2) orelse {
            c.lua_pushnil(state);
            return 1;
        };
        if (provider_name.len == 0 or !pushProviderCatalog(state, meta.entries, provider_name)) {
            c.lua_pushnil(state);
        }
        return 1;
    }

    fn catalogNewIndex(state_or_null: ?State) callconv(.c) c_int {
        const state = state_or_null orelse return 0;
        lua.raise(state, "model catalog is read-only", .{});
    }

    fn catalogPairs(state_or_null: ?State) callconv(.c) c_int {
        const state = state_or_null orelse return 0;
        _ = checkCatalogView(state);
        c.lua_pushinteger(state, 0);
        c.lua_pushcclosure(state, catalogNext, 1);
        c.lua_pushvalue(state, 1);
        c.lua_pushnil(state);
        return 3;
    }

    fn catalogNext(state_or_null: ?State) callconv(.c) c_int {
        const state = state_or_null orelse return 0;
        const meta = checkCatalogView(state);
        const cursor_raw = c.lua_tointegerx(state, c.lua_upvalueindex(1), null);
        var index: usize = if (cursor_raw > 0) @intCast(cursor_raw) else 0;
        while (index < meta.entries.len) : (index += 1) {
            const entry = meta.entries[index];
            if (entry.non_text_output or entry.provider.len == 0) continue;
            if (seenCatalogProvider(meta.entries[0..index], entry.provider)) continue;
            c.lua_pushinteger(state, @intCast(index + 1));
            c.lua_replace(state, c.lua_upvalueindex(1));
            lua.pushString(state, entry.provider);
            _ = pushProviderCatalog(state, meta.entries, entry.provider);
            return 2;
        }
        c.lua_pushinteger(state, @intCast(meta.entries.len));
        c.lua_replace(state, c.lua_upvalueindex(1));
        c.lua_pushnil(state);
        return 1;
    }

    fn seenCatalogProvider(entries: []const model_catalog.ModelMeta, provider_name: []const u8) bool {
        for (entries) |entry| {
            if (entry.non_text_output) continue;
            if (std.mem.eql(u8, entry.provider, provider_name)) return true;
        }
        return false;
    }

    fn pushProviderCatalog(state: State, entries: []const model_catalog.ModelMeta, provider_name: []const u8) bool {
        var count: usize = 0;
        for (entries) |entry| {
            if (!entry.non_text_output and std.mem.eql(u8, entry.provider, provider_name)) count += 1;
        }
        if (count == 0) return false;
        c.lua_createtable(state, 0, @intCast(@min(count, std.math.maxInt(c_int))));
        for (entries) |entry| {
            if (entry.non_text_output or !std.mem.eql(u8, entry.provider, provider_name)) continue;
            lua.pushString(state, entry.id);
            pushCatalogModel(state, entry);
            c.lua_rawset(state, -3);
        }
        return true;
    }

    fn pushCatalogModel(state: State, entry: model_catalog.ModelMeta) void {
        lua.push(state, .{
            .id = entry.id,
            .context_window = if (entry.context_window > 0) entry.context_window else null,
            .max_output = entry.max_output,
            .cost = entry.cost,
            .images = entry.images,
            .reasoning = entry.reasoning,
            .levels = if (levelsNonEmpty(entry.levels)) entry.levels else null,
            .cache_ttl = entry.cache_ttl,
        });
    }

    fn levelsNonEmpty(levels: config.Levels) bool {
        inline for (comptime @typeInfo(config.Levels).@"struct".field_names) |name| {
            if (@field(levels, name) != null) return true;
        }
        return false;
    }

    const SourceFields = struct {
        command: ?[]const []const u8 = null,
        env: ?[]const u8 = null,

        pub fn check(self: SourceFields) ?[]const u8 {
            const command = self.command orelse return null;
            return if (command.len == 0) "command must not be empty" else null;
        }
    };

    fn sourcesOf(state: State, arena: Allocator, given: lua.Named(SourceFields)) []const auth.Source {
        const sources = arena.alloc(auth.Source, given.items.len) catch outOfMemory(state);
        for (sources, given.items) |*source, item| {
            source.* = .{ .provider = item.name, .command = item.value.command, .env = item.value.env };
        }
        return sources;
    }

    fn keyAt(state: State, arena: Allocator, index: c_int, who: []const u8) []const u8 {
        if (c.lua_type(state, index) != c.LUA_TSTRING) lua.raise(state, "{s}: a name must be a string", .{who});
        return arena.dupe(u8, lua.string(state, index).?) catch outOfMemory(state);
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

    /// Runs the Lua file at the absolute `path`. An error in the file, or a file that
    /// cannot be read, becomes a notice.
    pub fn loadFile(self: *Host, arena: Allocator, path: []const u8) error{OutOfMemory}!void {
        const source = Io.Dir.cwd().readFileAlloc(
            self.io,
            path,
            arena,
            .limited(max_source_bytes),
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return self.note(.err, "cannot read {s}: {t}", .{ path, err }),
        };
        try self.loadSource(source, try arena.printSentinel("@{s}", .{Io.Dir.path.basename(path)}, 0));
    }

    const max_source_bytes = 16 * 1024 * 1024;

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

    /// Dispatches the functions of Lua actions asynchronously.
    pub fn caller(self: *Host) actions.Caller {
        return .{
            .ctx = self,
            .call = callBound,
            .call_options = callBoundOptions,
            .stop = stopKeys,
            .list = listCustomActions,
            .lookup = lookupCustomAction,
            .lookup_param = lookupCustomActionParam,
            .set_changed = setActionsChanged,
            .idle = backgroundIdleCallback,
        };
    }

    fn backgroundIdleCallback(ctx: *anyopaque) bool {
        const self: *Host = @ptrCast(@alignCast(ctx));
        return self.backgroundIdle();
    }

    fn setActionsChanged(ctx: *anyopaque, changed: ?actions.Caller.Changed) void {
        const self: *Host = @ptrCast(@alignCast(ctx));
        const guard = self.custom_actions.lock(self.io);
        defer guard.unlock(self.io);
        guard.value.changed = changed;
    }

    fn listCustomActions(ctx: *anyopaque, arena: Allocator) Allocator.Error![]const actions.Scoped {
        const self: *Host = @ptrCast(@alignCast(ctx));
        const guard = self.custom_actions.lock(self.io);
        defer guard.unlock(self.io);
        const entries = guard.value.entries.items;
        const out = try arena.alloc(actions.Scoped, entries.len);
        for (entries, out) |entry, *dst| {
            const ui = try arena.alloc([]const u8, entry.ui.len);
            for (entry.ui, ui) |name, *ui_dst| ui_dst.* = try arena.dupe(u8, name);
            const params = try arena.alloc(actions.Param, entry.params.len);
            for (entry.params, params) |p, *p_dst| p_dst.* = try owned.dupe(arena, p.param);
            dst.* = .{
                .available = .{
                    .name = try arena.dupe(u8, entry.name),
                    .label = try arena.dupe(u8, entry.label),
                    .description = try arena.dupe(u8, entry.description),
                    .source = .extension,
                    .params = params,
                    .hidden = entry.hidden,
                },
                .ui = ui,
            };
        }
        return out;
    }

    fn lookupCustomAction(ctx: *anyopaque, name: []const u8) ?i32 {
        const self: *Host = @ptrCast(@alignCast(ctx));
        const guard = self.custom_actions.lock(self.io);
        defer guard.unlock(self.io);
        for (guard.value.entries.items) |entry| {
            if (std.mem.eql(u8, entry.name, name)) return entry.function;
        }
        return null;
    }

    fn lookupCustomActionParam(ctx: *anyopaque, name: []const u8, param: []const u8) ?i32 {
        const self: *Host = @ptrCast(@alignCast(ctx));
        const guard = self.custom_actions.lock(self.io);
        defer guard.unlock(self.io);
        for (guard.value.entries.items) |entry| {
            if (!std.mem.eql(u8, entry.name, name)) continue;
            for (entry.params) |p| {
                if (std.mem.eql(u8, p.param.name, param)) return p.options_ref;
            }
            return null;
        }
        return null;
    }

    fn callBound(
        ctx: *anyopaque,
        function: i32,
        args_json: []const u8,
        peer: ?u32,
        agent: []const u8,
        done: actions.Caller.Done,
    ) error{OutOfMemory}!void {
        return callBoundMode(ctx, function, args_json, peer, agent, done, .execute);
    }

    fn callBoundOptions(
        ctx: *anyopaque,
        function: i32,
        args_json: []const u8,
        peer: ?u32,
        agent: []const u8,
        done: actions.Caller.Done,
    ) error{OutOfMemory}!void {
        return callBoundMode(ctx, function, args_json, peer, agent, done, .options);
    }

    fn callBoundMode(
        ctx: *anyopaque,
        function: i32,
        args_json: []const u8,
        peer: ?u32,
        agent: []const u8,
        done: actions.Caller.Done,
        mode: BoundRun.Mode,
    ) error{OutOfMemory}!void {
        const self: *Host = @ptrCast(@alignCast(ctx));
        const posted = try Posted.create(self, .task, null, null);
        errdefer posted.destroy();
        const arena = posted.work.scratch.allocator();
        posted.work.peer = peer;
        posted.work.blocks_agent = false;
        posted.run = .{ .key = .{
            .host = self,
            .function = function,
            .args_json = try arena.dupe(u8, args_json),
            .agent_id = try arena.dupe(u8, agent),
            .arena = arena,
            .done = done,
            .mode = mode,
        } };
        self.post(posted, BoundRun, &posted.run.key);
    }

    fn stopKeys(ctx: *anyopaque) void {
        const self: *Host = @ptrCast(@alignCast(ctx));
        self.stopPosted(.key);
    }

    /// Receives the results of UI action calls that Lua started.
    pub fn uiResultHandler(self: *Host) Core.UiResultHandler {
        return .{ .ctx = self, .deliver = deliverUiResult };
    }

    fn deliverUiResult(ctx: *anyopaque, result: Core.UiResult, ended: Ended) error{OutOfMemory}!void {
        const self: *Host = @ptrCast(@alignCast(ctx));
        const posted = try Posted.create(self, .task, null, ended);
        errdefer posted.destroy();
        const copy = try result.dupe(posted.work.scratch.allocator());
        posted.run = .{ .ui_result = .{ .host = self, .result = copy } };
        self.post(posted, UiResultRun, &posted.run.ui_result);
    }

    /// Dispatches user replies for Lua-created dialogs.
    pub fn dialogHandler(self: *Host) dialogs.Handler {
        return .{ .ctx = self, .deliver = deliverReply };
    }

    fn deliverReply(ctx: *anyopaque, reply: dialogs.Reply, ended: Ended) error{OutOfMemory}!void {
        const self: *Host = @ptrCast(@alignCast(ctx));
        errdefer self.refuseWait(reply.id, "out of memory");
        const posted = try Posted.create(self, .task, null, ended);
        errdefer posted.destroy();
        const copy = try reply.dupe(posted.work.scratch.allocator());
        posted.run = .{ .delivery = .{ .host = self, .reply = copy } };
        posted.work.delivering = reply.id;
        self.post(posted, DeliverRun, &posted.run.delivery);
    }

    const Posted = struct {
        work: Job,
        node: std.DoublyLinkedList.Node = .{},
        ended: ?Ended,
        run: union(enum) {
            key: BoundRun,
            delivery: DeliverRun,
            timer: TimerRun,
            task: TaskRun,
            ui_result: UiResultRun,
        },

        fn create(host: *Host, kind: LuaActor.Kind, abort: ?*const Latch, ended: ?Ended) error{OutOfMemory}!*Posted {
            const self = try host.gpa.create(Posted);
            self.* = .{ .work = undefined, .ended = ended, .run = undefined };
            self.work.init(host, kind, abort);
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
                const guard = host.posted.lock(host.io);
                defer guard.unlock(host.io);
                guard.value.remove(&self.node);
            }
            if (request.failure != null) switch (self.run) {
                .key, .ui_result => host.showLine(.err, work.message()),
                .delivery => |delivery| host.failedDelivery(delivery.reply, work.message()),
                .timer => if (!host.isTimersStopping()) host.showLine(.err, work.message()),
                .task => |run| if (run.task.showsFailure()) host.showLine(.err, work.message()),
            };
            switch (self.run) {
                .timer => |timer_run| host.finishTimer(timer_run.id),
                .task => |run| {
                    run.task.settle();
                    host.releaseTask();
                },
                .key => |key_run| {
                    const outcome: actions.Caller.Outcome = if (request.failure != null)
                        .{ .err = work.message() }
                    else
                        .{ .ok = key_run.result_json };
                    const done = key_run.done;
                    var scratch = self.work.scratch;
                    self.work.scratch = .init(host.scratch.child_allocator);
                    defer scratch.deinit();
                    self.destroy();
                    done.call(outcome);
                    return;
                },
                .delivery, .ui_result => {},
            }
            const ended = self.ended;
            self.destroy();
            if (ended) |cb| cb.call();
        }
    };

    fn isTimersStopping(self: *Host) bool {
        return self.timers.load(self.io).phase == .stopping;
    }

    fn isTimerRunning(self: *Host, id: u32) bool {
        const guard = self.timers.lock(self.io);
        defer guard.unlock(self.io);
        if (guard.value.phase == .stopping) return false;
        for (guard.value.entries.items) |timer| {
            if (timer.id == id) return timer.state == .running;
        }
        return false;
    }

    fn nextTimerDeadline(ctx: *anyopaque) ?Io.Timestamp {
        const self: *Host = @ptrCast(@alignCast(ctx));
        const guard = self.timers.lock(self.io);
        defer guard.unlock(self.io);
        const timers = guard.value;
        if (timers.phase != .started) return null;
        var earliest: ?Io.Timestamp = null;
        for (timers.entries.items) |timer| {
            if (timer.state != .armed) continue;
            if (earliest == null or timer.due.nanoseconds < earliest.?.nanoseconds) {
                earliest = timer.due;
            }
        }
        const due = earliest orelse return null;
        if (timers.now_ns != null) {
            return if (due.nanoseconds <= timers.now(self.io).nanoseconds) Io.Timestamp.zero else null;
        }
        return due;
    }

    fn tickTimers(ctx: *anyopaque) void {
        const self: *Host = @ptrCast(@alignCast(ctx));
        const Due = struct { id: u32, function: i32, agent_id: ?[]const u8 };
        var batch: [32]Due = undefined;
        while (true) {
            var count: usize = 0;
            {
                const guard = self.timers.lock(self.io);
                defer guard.unlock(self.io);
                const timers = guard.value;
                if (timers.phase != .started) return;
                const now = timers.now(self.io);
                for (timers.entries.items) |*timer| {
                    if (count == batch.len) break;
                    if (timer.state != .armed) continue;
                    if (timer.due.nanoseconds > now.nanoseconds) continue;
                    timer.state = .running;
                    timers.running += 1;
                    batch[count] = .{ .id = timer.id, .function = timer.function, .agent_id = timer.agent_id };
                    count += 1;
                }
            }
            for (batch[0..count]) |due| self.postTimer(due.id, due.function, due.agent_id);
            if (count < batch.len) break;
        }
    }

    fn postTimer(self: *Host, id: u32, function: i32, agent_id: ?[]const u8) void {
        const posted = Posted.create(self, .hook, null, null) catch {
            self.showLine(.err, "out of memory");
            self.finishTimer(id);
            return;
        };
        const arena = posted.work.scratch.allocator();
        const copied_agent: ?[]const u8 = if (agent_id) |owner| arena.dupe(u8, owner) catch {
            posted.destroy();
            self.showLine(.err, "out of memory");
            self.finishTimer(id);
            return;
        } else null;
        posted.work.blocks_agent = false;
        posted.run = .{ .timer = .{
            .host = self,
            .id = id,
            .function = function,
            .agent_id = copied_agent,
            .arena = arena,
        } };
        self.post(posted, TimerRun, &posted.run.timer);
    }

    fn finishTimer(self: *Host, id: u32) void {
        var unref: i32 = c.LUA_NOREF;
        {
            const guard = self.timers.lock(self.io);
            defer guard.unlock(self.io);
            const timers = guard.value;
            assert(timers.running > 0);
            timers.running -= 1;
            if (timers.idle()) guard.broadcast(self.io);
            for (timers.entries.items, 0..) |*timer, idx| {
                if (timer.id != id) continue;
                if (timer.state == .running and timers.phase != .stopping) {
                    if (timer.interval_ns) |interval| {
                        timer.state = .armed;
                        timer.due = timers.now(self.io).addDuration(.{ .nanoseconds = interval });
                        return;
                    }
                }
                unref = timer.function;
                if (timer.agent_id) |owner| self.gpa.free(owner);
                _ = timers.entries.swapRemove(idx);
                break;
            }
        }
        if (unref != c.LUA_NOREF) c.luaL_unref(self.vm.state, c.LUA_REGISTRYINDEX, unref);
    }

    fn post(self: *Host, posted: *Posted, comptime T: type, ctx: *anyopaque) void {
        const request = &posted.work.request;
        request.ctx = ctx;
        request.start = T.start;
        request.finish = T.finish;
        request.ended = Posted.end;
        {
            const guard = self.posted.lock(self.io);
            defer guard.unlock(self.io);
            guard.value.append(&posted.node);
        }
        self.lua_actor.post(request);
    }

    fn stopPosted(self: *Host, only: ?std.meta.Tag(@FieldType(Posted, "run"))) void {
        var signaled = false;
        {
            const guard = self.posted.lock(self.io);
            defer guard.unlock(self.io);
            var next = guard.value.first;
            while (next) |node| : (next = node.next) {
                const posted: *Posted = @alignCast(@fieldParentPtr("node", node));
                if (only == null or posted.run == only.?) {
                    posted.work.request.cancel.set(self.io);
                    signaled = true;
                }
            }
        }
        if (signaled) self.lua_actor.wake();
    }

    /// Cancels the agent's `ctx.async.start` tasks.
    fn stopTasks(ctx: ?*anyopaque, agent_id: []const u8) void {
        const self: *Host = @ptrCast(@alignCast(ctx orelse return));
        {
            const guard = self.posted.lock(self.io);
            defer guard.unlock(self.io);
            var next = guard.value.first;
            while (next) |node| : (next = node.next) {
                const posted: *Posted = @alignCast(@fieldParentPtr("node", node));
                if (posted.run != .task) continue;
                const owner = posted.run.task.agent_id orelse continue;
                if (std.mem.eql(u8, owner, agent_id)) posted.work.request.cancel.set(self.io);
            }
        }
        self.lua_actor.wake();
    }

    const Admission = enum { ok, stopping, too_many };

    /// Counts a new task, unless the host stops or has too many tasks. Pair
    /// `ok` with `releaseTask`.
    fn admitTask(self: *Host) Admission {
        const guard = self.timers.lock(self.io);
        defer guard.unlock(self.io);
        if (guard.value.phase == .stopping) return .stopping;
        if (guard.value.tasks >= max_tasks) return .too_many;
        guard.value.tasks += 1;
        return .ok;
    }

    fn releaseTask(self: *Host) void {
        const guard = self.timers.lock(self.io);
        defer guard.unlock(self.io);
        assert(guard.value.tasks > 0);
        guard.value.tasks -= 1;
        if (guard.value.idle()) guard.broadcast(self.io);
    }

    fn failedDelivery(self: *Host, reply: dialogs.Reply, message: []const u8) void {
        const hook = self.awaitedBy(reply.id);
        // Omit error text for hook dialogs because it may contain tool arguments.
        if (hook) |name| {
            var buffer: [256]u8 = undefined;
            const text = std.mem.print(&buffer, "the dialog of the hook {s} failed", .{name}) catch
                "the dialog of a hook failed";
            self.showLine(.err, text);
        } else self.showLine(.err, message);
        var finish: DialogFinish = .{ .host = self, .id = reply.id };
        self.vm.protect(DialogFinish, DialogFinish.body, &finish) catch |err| switch (err) {
            // Table deletion does not allocate; only a finalizer can fail.
            error.Lua => _ = self.vm.takeError(),
        };
    }

    fn removeDialog(self: *Host, id: u32) void {
        var finish: DialogFinish = .{ .host = self, .id = id };
        var work: Job = undefined;
        work.init(self, .task, null);
        defer work.deinit();
        self.runBody(&work, DialogFinish, DialogFinish.body, &finish) catch |err| switch (err) {
            // Table deletion does not allocate; only a finalizer can fail.
            error.Lua => {},
        };
    }

    const DialogFinish = struct {
        host: *Host,
        id: u32,

        fn body(vm: *lua.Vm, self: *DialogFinish) void {
            self.host.finishDialog(vm.state, self.id, null, false);
        }
    };

    fn awaitedBy(self: *Host, id: u32) ?[]const u8 {
        const guard = self.waits.lock(self.io);
        defer guard.unlock(self.io);
        const wait = guard.value.get(id) orelse return null;
        return wait.hook;
    }

    /// Removes dialog `id` from `open_dialogs` and wakes any waiting hook once.
    /// Must run on the VM actor.
    fn finishDialog(self: *Host, state: State, id: u32, reason: ?[]const u8, answered: bool) void {
        _ = c.lua_rawgeti(state, c.LUA_REGISTRYINDEX, self.open_dialogs);
        c.lua_pushnil(state);
        c.lua_rawseti(state, -2, id);
        c.lua_settop(state, -2);
        const guard = self.waits.lock(self.io);
        defer guard.unlock(self.io);
        const wait = guard.value.getPtr(id) orelse return;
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

    /// Registers a wait on open dialog `id` for `hook_name`. Returns null on
    /// success, or a refusal reason on failure. Must run on the VM actor.
    fn registerWait(
        self: *Host,
        state: State,
        id: u32,
        hook_name: []const u8,
        answered: *Io.Event,
    ) ?[]const u8 {
        _ = c.lua_rawgeti(state, c.LUA_REGISTRYINDEX, self.open_dialogs);
        const open = c.lua_rawgeti(state, -1, id) == c.LUA_TTABLE;
        c.lua_settop(state, -3);
        if (!open) return no_answer;
        const kept: error{ Interrupted, Taken, OutOfMemory }!void = kept: {
            if (self.vm.stopped != null) break :kept error.Interrupted;
            if (self.lua_actor.running.?.stopped != null) break :kept error.Interrupted;
            const guard = self.waits.lock(self.io);
            defer guard.unlock(self.io);
            const entry = guard.value.getOrPut(self.gpa, id) catch |err| break :kept err;
            if (entry.found_existing) break :kept error.Taken;
            entry.value_ptr.* = .{ .hook = hook_name, .answered = answered };
            break :kept {};
        };
        kept catch |err| switch (err) {
            error.Taken => return "another hook waits for this dialog",
            error.Interrupted, error.OutOfMemory => {
                self.closeDialogOnActor(state, id);
                return if (err == error.Interrupted) "interrupted by the user" else "out of memory";
            },
        };
        return null;
    }

    fn closeDialogOnActor(self: *Host, state: State, id: u32) void {
        if (self.awaitedBy(id) != null) return;
        if (self.core.close_dialog) |close| close(self.core.ctx, id);
        self.finishDialog(state, id, null, false);
    }

    /// Waits outside the VM for dialog `id` to resolve and returns its block
    /// reason in `arena` (or null if allowed). Closes the dialog on `stop` or cancel.
    fn awaitDialog(
        self: *Host,
        arena: Allocator,
        id: u32,
        answered: *Io.Event,
        stop: ?*const Latch,
    ) ?[]const u8 {
        var canceled = false;
        if (stop) |flag| {
            var listener: Latch.Listener = .{ .event = answered };
            flag.listen(self.io, &listener);
            defer flag.unlisten(self.io, &listener);
            answered.wait(self.io) catch |err| switch (err) {
                error.Canceled => canceled = true,
            };
        } else {
            answered.waitUncancelable(self.io);
        }
        const ended = blk: {
            const guard = self.waits.lock(self.io);
            defer guard.unlock(self.io);
            const wait = guard.value.get(id).?;
            if (!wait.done) break :blk null;
            break :blk guard.value.fetchRemove(id).?.value;
        } orelse {
            self.dropWait(id);
            if (canceled) self.io.recancel();
            return "interrupted by the user";
        };
        if (canceled) self.io.recancel();
        const text = ended.reason orelse return ended.refused;
        defer self.gpa.free(text);
        return arena.dupe(u8, text) catch "out of memory";
    }

    /// Refuses the wait for dialog `id` with `reason`, from any task.
    fn refuseWait(self: *Host, id: u32, reason: []const u8) void {
        const guard = self.waits.lock(self.io);
        defer guard.unlock(self.io);
        const wait = guard.value.getPtr(id) orelse return;
        if (wait.done) return;
        wait.done = true;
        wait.refused = reason;
        wait.answered.set(self.io);
    }

    /// Closes dialog `id` and ends its hook's wait. Runs outside the VM.
    fn dropWait(self: *Host, id: u32) void {
        if (self.core.close_dialog) |close| close(self.core.ctx, id);
        self.removeDialog(id);
        const guard = self.waits.lock(self.io);
        defer guard.unlock(self.io);
        const ended = guard.value.fetchRemove(id).?.value;
        if (ended.reason) |text| self.gpa.free(text);
    }

    /// Returns a `tools.Notify` handle that forwards notices to `showLine`.
    pub fn notifier(self: *Host) tools.Notify {
        return .{ .ctx = self, .send = sendLine };
    }

    fn sendLine(ctx: *anyopaque, level: tools.Notify.Level, text: []const u8) void {
        const self: *Host = @ptrCast(@alignCast(ctx));
        self.showLine(level, text);
    }

    pub fn showLine(self: *Host, level: tools.Notify.Level, text: []const u8) void {
        if (self.sink) |sink| {
            sink.send(sink.ctx, level, text);
        } else {
            // ziglint-ignore: Z026
            self.note(level, "{s}", .{text}) catch {};
        }
    }

    fn note(
        self: *Host,
        level: tools.Notify.Level,
        comptime format: []const u8,
        args: anytype,
    ) error{OutOfMemory}!void {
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
        check: runtime.Check,
        agent: []const u8,
        abandoned: *const runtime.Abandoned,
    ) Allocator.Error!?sandbox.Decision {
        const self: *Host = @ptrCast(@alignCast(ctx));
        if (abandoned.isSet()) return null;
        var run: SandboxRun = .{ .host = self, .arena = arena, .function = function, .check = check, .agent = agent };
        defer {
            if (run.wait) |id| self.dropWait(id);
            if (run.pending_dialog) |id| if (self.awaitedBy(id) == null) {
                if (self.core.close_dialog) |close| close(self.core.ctx, id);
                self.removeDialog(id);
            };
        }
        var work: Job = undefined;
        work.init(self, .hook, abandoned);
        defer work.deinit();
        self.runWith(&work, SandboxRun, &run) catch {
            if (work.request.stopped == .interrupted or abandoned.isSet()) return null;
            const message = try commandError(arena, check.command, work.message());
            self.showLine(.err, message);
            return .{ .deny = message };
        };
        if (abandoned.isSet()) return null;
        if (work.request.stopped) |stop| {
            if (stop == .interrupted) return null;
            const message = try commandError(arena, check.command, "timed out");
            self.showLine(.err, message);
            return .{ .deny = message };
        }
        if (run.wait) |id| {
            run.wait = null;
            const reason = self.awaitDialog(arena, id, &run.answered, abandoned);
            if (abandoned.isSet()) return null;
            if (reason) |text| return .{ .deny = text };
            return .{ .rules = run.dialog_rules };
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

const outOfMemory = lua.outOfMemory;

/// Reads string field `key` from the table at `index` into `arena`. Raises a
/// Lua error on type mismatch or when a required field is nil.
fn stringField(
    state: State,
    arena: Allocator,
    index: c_int,
    comptime who: []const u8, // ziglint-ignore: Z023
    comptime key: [:0]const u8, // ziglint-ignore: Z023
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

/// The first problem with the `background` and `visibility` properties of
/// `parameters_json`, or null.
fn parameterProblem(arena: Allocator, parameters_json: []const u8, background: bool) Allocator.Error!?[]const u8 {
    if (try tools.schema.visibilityProblem(arena, parameters_json)) |problem| return problem;
    const bg = try tools.schema.backgroundSchema(arena, parameters_json);
    if (bg.declared) {
        if (!background) return "a tool with background = false cannot declare a background parameter";
        if (!bg.is_boolean) return "the background parameter must be a boolean";
    }
    return null;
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
    base: ?*const tools.Tool,
    advance: ?c_int,
    prompt: ?c_int,
    render_call: ?c_int,
    render_result: ?c_int,
    render_progress: ?c_int,
};

const Namespace = struct {
    description: ?lua.Text = null,
    visibility: ?tools.Visibility = null,
    collapse: bool = false,
    icon: ?lua.Text = null,
};

const PendingTool = struct {
    registered: *tools.Tool,
    base: ?*const tools.Tool,
    inherit_name: bool,
    explicit_icon: bool,
    explicit_visibility: bool,

    fn apply(self: PendingTool, ns: Namespace) void {
        const member = self.registered;
        if (self.base) |base| {
            if (!self.explicit_icon) member.icon = base.icon;
            if (!self.explicit_visibility) member.visibility = base.visibility;
            if (self.inherit_name) {
                member.namespace_description = base.namespace_description;
                member.collapse = base.collapse;
                return;
            }
        }
        member.namespace_description = if (ns.description) |description| description.text else null;
        member.collapse = ns.collapse;
        if (!self.explicit_icon) {
            if (ns.icon) |icon| if (icon.text.len > 0) {
                member.icon = icon.text;
            };
        }
        if (!self.explicit_visibility) member.visibility = ns.visibility orelse member.visibility;
    }
};

const NamespaceConfig = struct {
    host: *Host,
    registered: registry.Registry,
    settings: std.StringHashMapUnmanaged(Namespace) = .empty,
    outcome: Allocator.Error!void = {},

    const who = "jig.tool.namespaces";

    fn apply(vm: *lua.Vm, self: *NamespaceConfig) void {
        vm.protect(NamespaceConfig, read, self) catch {
            self.outcome = self.host.note(.err, "{s}", .{vm.takeMessage()});
        };
        for (self.host.pending_tools.items) |pending| {
            const name = pending.registered.name;
            const ns = if (std.mem.find(u8, name, "__")) |sep| self.settings.get(name[0..sep]) else null;
            pending.apply(ns orelse .{});
        }
    }

    fn read(vm: *lua.Vm, self: *NamespaceConfig) void {
        const state = vm.state;
        _ = c.lua_getglobal(state, "jig");
        _ = c.lua_getfield(state, -1, "tool");
        if (c.lua_getfield(state, -1, "namespaces") != c.LUA_TTABLE)
            lua.raise(state, who ++ " must be a table", .{});
        const index = c.lua_gettop(state);
        c.lua_pushnil(state);
        while (c.lua_next(state, index) != 0) : (c.lua_settop(state, -2)) {
            c.lua_pushcclosure(state, readEntry, 0);
            c.lua_pushlightuserdata(state, self);
            c.lua_pushvalue(state, index + 1);
            c.lua_pushvalue(state, index + 2);
            vm.call(3, 0) catch {
                const key = index + 1;
                const name = if (c.lua_type(state, key) == c.LUA_TSTRING) lua.string(state, key) orelse "" else "";
                self.host.note(.err, "Invalid namespace '{s}': {s}", .{ name, vm.takeMessage() }) catch |err| {
                    self.outcome = err;
                    return;
                };
            };
        }
    }

    fn readEntry(raw: ?State) callconv(.c) c_int {
        const state = raw orelse unreachable;
        const self: *NamespaceConfig = @ptrCast(@alignCast(c.lua_touserdata(state, 1)));
        const arena = self.host.kept.allocator();
        const scratch = self.host.jobArena();
        const name = Host.keyAt(state, scratch, 2, who);
        checkNamespace(state, name);
        if (self.registered.find(name) != null)
            lua.raise(state, who ++ ": '{s}' is a standalone tool", .{name});
        const path: lua.Path = .{ .field = .{ .of = &.{ .setting = who }, .name = name } };
        const settings = lua.read(state, Namespace, arena, 3, path);
        self.settings.put(scratch, name, settings) catch outOfMemory(state);
        return 0;
    }
};

fn hasNamespace(host: *const Host, name: []const u8) bool {
    if (host.tool_registry) |made| return made.hasNamespace(name);
    const builder = host.builder orelse return false;
    return builder.registry().hasNamespace(name);
}

fn checkToolName(state: State, name: []const u8) void {
    if (name.len == 0 or std.mem.findScalar(u8, name, '.') != null or std.mem.find(u8, name, "__") != null)
        lua.raise(state, "jig.tool: invalid name '{s}'", .{name});
}

fn checkNamespace(state: State, name: []const u8) void {
    checkToolName(state, name);
    if (name[name.len - 1] == '_') lua.raise(state, "jig.tool: namespace cannot end in underscore", .{});
}

const ToolFields = struct {
    extends: ?[]const u8 = null,
    name: ?[]const u8 = null,
    description: ?lua.Text = null,
    icon: ?Icon = null,
    prompt: ?Prompt = null,
    parameters: ?Schema = null,
    result: ?Schema = null,
    visibility: ?tools.Visibility = null,
    background: ?bool = null,
    advance: ?lua.Function = null,
    rendercall: ?lua.Function = null,
    renderresult: ?lua.Function = null,
    renderprogress: ?lua.Function = null,

    const Icon = struct {
        /// Null when the tool has no icon.
        name: ?[]const u8,

        pub fn fromLua(reader: *lua.Reader, path: *const lua.Path, index: c_int) Icon {
            switch (c.lua_type(reader.state, index)) {
                c.LUA_TSTRING => {
                    const text = reader.value(lua.Text, path, index).text;
                    return .{ .name = if (text.len > 0) text else null };
                },
                c.LUA_TBOOLEAN => if (!reader.value(bool, path, index)) return .{ .name = null },
                else => {},
            }
            reader.mustBe(path, "a string or false");
        }
    };

    const Prompt = union(enum) {
        lines: []const []const u8,
        function: lua.Function,

        pub fn fromLua(reader: *lua.Reader, path: *const lua.Path, index: c_int) Prompt {
            return switch (c.lua_type(reader.state, index)) {
                c.LUA_TFUNCTION => .{ .function = reader.value(lua.Function, path, index) },
                c.LUA_TTABLE => .{ .lines = reader.value([]const []const u8, path, index) },
                else => reader.mustBe(path, "a list of strings or a function"),
            };
        }
    };

    const Schema = struct {
        json: []const u8,

        pub fn fromLua(reader: *lua.Reader, path: *const lua.Path, index: c_int) Schema {
            if (c.lua_type(reader.state, index) != c.LUA_TTABLE) reader.mustBe(path, "a table");
            const raw = reader.value(lua.Json, path, index).text;
            return .{ .json = tools.schema.orderProperties(reader.arena, raw) catch outOfMemory(reader.state) };
        }
    };

    pub fn check(self: ToolFields) ?[]const u8 {
        if (self.extends != null) return null;
        if (self.name == null) return "name is required";
        return if (self.advance == null) "advance is required" else null;
    }
};

fn refOf(function: ?lua.Function) ?c_int {
    return if (function) |given| given.ref else null;
}

fn tool(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null orelse unreachable;
    c.lua_remove(state, 1);
    const host = Host.of(state);
    const builder = host.builder orelse lua.raise(state, "jig.tool: only available during init", .{});
    const who = "jig.tool";
    const arena = host.kept.allocator();
    const fields = lua.read(state, ToolFields, arena, 1, .{ .call = who });

    const base: ?*const tools.Tool = if (fields.extends) |extends_name|
        host.registered(protocol.internalToolName(arena, extends_name) catch outOfMemory(state)) orelse
            lua.raise(state, who ++ ": unknown tool '{s}'", .{extends_name})
    else
        null;
    const local = fields.name;
    const name = if (local) |member| blk: {
        if (std.mem.findScalar(u8, member, '.')) |dot| {
            const prefix = member[0..dot];
            checkNamespace(state, prefix);
            checkToolName(state, member[dot + 1 ..]);
            if (host.registered(prefix) != null)
                lua.raise(state, who ++ ": '{s}' is a standalone tool", .{prefix});
            break :blk protocol.internalToolName(arena, member) catch outOfMemory(state);
        }
        checkToolName(state, member);
        if (hasNamespace(host, member)) lua.raise(state, who ++ ": '{s}' is a namespace", .{member});
        break :blk member;
    } else (base orelse unreachable).name;
    const inherited = if (local == null) base else null;
    const description = if (fields.description) |given| given.text else if (base) |b| b.description else "";
    const prompt_ref: ?c_int = if (fields.prompt) |given| switch (given) {
        .function => |function| function.ref,
        .lines => null,
    } else null;
    const prompt_inherited = fields.prompt == null and base != null;
    const guidelines: []const []const u8 = if (fields.prompt) |given| switch (given) {
        .function => &.{},
        .lines => |lines| lines,
    } else if (base) |b| b.prompt else &.{};
    const parameters = if (fields.parameters) |given|
        given.json
    else if (base) |b| b.parameters_json else "{\"type\":\"object\",\"properties\":{}}";
    const result_schema = if (fields.result) |given| given.json else if (base) |b| b.result_json else "";
    const icon = if (fields.icon) |given| given.name else if (base) |b| b.icon else null;
    const annotations: tools.Annotations = if (base) |b| b.annotations else .{};
    const background = fields.background orelse if (base) |b| b.background else true;
    if (base == null or fields.parameters != null or background != base.?.background) {
        if (parameterProblem(host.jobArena(), parameters, background) catch outOfMemory(state)) |problem| {
            lua.raise(state, "{s}: {s}", .{ who, problem });
        }
    }
    const kept = arena.create(LuaTool) catch outOfMemory(state);
    kept.* = .{
        .host = host,
        .base = base,
        .advance = refOf(fields.advance),
        .prompt = prompt_ref,
        .render_call = refOf(fields.rendercall),
        .render_result = refOf(fields.renderresult),
        .render_progress = refOf(fields.renderprogress),
    };
    const pending = base != null or std.mem.find(u8, name, "__") != null;
    if (pending) host.pending_tools.ensureUnusedCapacity(host.gpa, 1) catch outOfMemory(state);
    const registered = builder.registerMutable(.{
        .name = name,
        .description = description,
        .parameters_json = parameters,
        .result_json = result_schema,
        .prompt = guidelines,
        .prompt_for = if (prompt_ref != null or (prompt_inherited and base != null and base.?.prompt_for != null))
            buildPrompt
        else
            null,
        .annotations = annotations,
        .visibility = fields.visibility orelse if (base) |b| b.visibility else .both,
        .background = background,
        .namespace_description = if (inherited) |b| b.namespace_description else null,
        .collapse = if (inherited) |b| b.collapse else false,
        .icon = icon,
        .ctx = kept,
        .advance = runTool,
        .render_call = showCall,
        .render_progress = if (fields.renderprogress != null or (base != null and base.?.render_progress != null))
            showProgress
        else
            null,
    }) catch outOfMemory(state);
    if (pending) {
        host.pending_tools.appendAssumeCapacity(.{
            .registered = registered,
            .base = base,
            .inherit_name = local == null,
            .explicit_icon = fields.icon != null,
            .explicit_visibility = fields.visibility != null,
        });
    }
    return 0;
}

const ToolRun = struct {
    host: *Host,
    tool: *const tools.Tool,
    exec_of: *const tools.Tool,
    function: c_int,
    state_json: ?[]const u8,
    arena: Allocator,
    input_json: []const u8,
    running: Host.Running,
    /// Whether the output belongs to a call of a tool that extends this one.
    shared: bool,
    problem: ?[]const u8 = null,
    result: tools.Result = undefined,

    fn start(ctx: *anyopaque, state: State) ?u16 {
        const self: *ToolRun = @ptrCast(@alignCast(ctx));
        const input = std.json.parseFromSliceLeaky(std.json.Value, self.arena, self.input_json, .{}) catch {
            self.problem = "the arguments are not JSON";
            return null;
        };
        _ = c.lua_rawgeti(state, c.LUA_REGISTRYINDEX, self.function);
        pushBase(state, self.host, self.running.ctx.env.metadata, 3);
        setTools(state, self.host, self.exec_of, .execute);
        c.lua_pushboolean(state, @intFromBool(self.running.ctx.call.background));
        c.lua_setfield(state, -2, "background");
        self.running.run_id = self.host.next_tool_run_id;
        self.host.next_tool_run_id +%= 1;
        c.lua_pushlightuserdata(state, self.host);
        lua.pushString(state, self.tool.name);
        c.lua_pushinteger(state, @bitCast(self.running.run_id));
        c.lua_pushcclosure(state, setProgress, 3);
        c.lua_setfield(state, -2, "progress");
        c.lua_pushlightuserdata(state, self.host);
        c.lua_pushinteger(state, @bitCast(self.running.run_id));
        c.lua_pushcclosure(state, writeOutput, 2);
        c.lua_setfield(state, -2, "output");
        lua.pushToolValue(state, input);
        if (self.state_json) |saved| {
            const parsed = std.json.parseFromSliceLeaky(std.json.Value, self.arena, saved, .{}) catch {
                self.problem = "the state is not JSON";
                return null;
            };
            lua.pushToolValue(state, parsed);
        } else c.lua_pushnil(state);
        return 3;
    }

    fn finish(ctx: *anyopaque, state: State, results: c_int) void {
        const self: *ToolRun = @ptrCast(@alignCast(ctx));
        if (self.problem != null) return;
        if (results > 3) lua.raise(state, "advance: expected at most three return values", .{});
        c.lua_settop(state, c.lua_gettop(state) - results + 3);
        const present = c.lua_type(state, -3) != c.LUA_TNIL;
        const advance = c.lua_type(state, -1) != c.LUA_TNIL;
        if (c.lua_type(state, -2) != c.LUA_TNIL and (present or advance)) {
            lua.raise(state, "advance: an error cannot accompany a result or state", .{});
        }
        const next = if (advance) blk: {
            const raw = encode(state, self.arena, -1, "advance");
            if (raw.len > tools.max_continue_state_bytes) {
                lua.raise(state, "advance: state exceeds {d} bytes", .{tools.max_continue_state_bytes});
            }
            break :blk raw;
        } else null;
        const saved_output = if (advance) self.saveOutput(state) else null;
        c.lua_settop(state, -2);
        defer {
            self.result.has_result = present;
            self.result.next = next;
            self.result.saved_output = saved_output;
        }
        if (advance and (!present or !self.running.ctx.call.automatic)) {
            self.result = .{
                .text = "",
                .details_json = if (present) encode(state, self.arena, -2, "advance") else "",
            };
            return;
        }
        const who = "advance";
        const is_error = c.lua_type(state, -1) != c.LUA_TNIL;
        const kind = c.lua_type(state, -2);
        const wrote = !self.output().isEmpty();
        const plain = !is_error and !wrote and kind == c.LUA_TSTRING;
        const details_json = if (plain)
            ""
        else if (kind == c.LUA_TNIL)
            if (wrote and !is_error) "null" else ""
        else
            encode(state, self.arena, -2, who);
        const said: ?c_int = if (is_error) -1 else if (plain) -2 else null;
        const message = if (said) |index| blk: {
            var len: usize = 0;
            const raw = c.luaL_tolstring(state, index, &len);
            break :blk self.arena.dupe(u8, raw[0..len]) catch outOfMemory(state);
        } else details_json;
        if (!wrote or self.shared) {
            self.result = self.made(state, message, is_error, details_json);
            return;
        }
        const text = self.output().finish(self.arena, if (is_error) message else "") catch outOfMemory(state);
        self.result = self.made(state, text.all, is_error, details_json);
        self.result.rest = text.rest;
        self.result.spilled = text.spilled;
        if (is_error) self.result.problem = message;
    }

    /// The output that the function writes to.
    fn output(self: *const ToolRun) *CallOutput {
        // lint-ignore: J011 -- runStep sets the output of each run
        return self.running.written.?;
    }

    /// Serializes the output written so far for the next step. A call that
    /// shares its output leaves it to the tool that extends it.
    fn saveOutput(self: *const ToolRun, state: State) ?[]const u8 {
        if (self.shared) return null;
        return self.output().save(self.arena) catch outOfMemory(state);
    }

    /// The result of a call whose function raised `message`.
    fn failed(self: *ToolRun, message: []const u8) tools.Result {
        if (self.shared or self.output().isEmpty()) return tools.fail(self.arena, "{s}", .{message});
        const text = self.output().finish(self.arena, message) catch
            return tools.fail(self.arena, "{s}", .{message});
        var result = tools.plainResult(self.arena, text.all, true);
        result.rest = text.rest;
        result.spilled = text.spilled;
        result.problem = message;
        return result;
    }

    /// Whether the call returns the text or structured value of `inner` unchanged.
    fn returns(
        self: *const ToolRun,
        state: State,
        inner: tools.Result,
        text: []const u8,
        details_json: []const u8,
    ) bool {
        if (std.mem.eql(u8, inner.text, text)) return true;
        if (inner.details_json.len == 0 or details_json.len == 0) return false;
        lua.pushToolValue(state, jsonOrNull(state, self.arena, inner.details_json));
        defer c.lua_settop(state, -2);
        return std.mem.eql(u8, encode(state, self.arena, -1, "ctx.tools"), details_json);
    }

    fn made(self: *ToolRun, state: State, text: []const u8, is_error: bool, details_json: []const u8) tools.Result {
        const host = self.host;
        const arena = self.arena;
        var result = tools.plainResult(arena, text, is_error);
        result.details_json = details_json;
        if (self.running.last) |inner| {
            const same = inner.is_error == is_error and self.returns(state, inner, text, details_json);
            if (same) result.images = inner.images;
        }
        switch (Renderer.of("render_result", self.tool)) {
            .lua => |renderer| {
                var show: ResultShow = .{
                    .host = host,
                    .function = renderer.function,
                    .of = renderer.of,
                    .arena = arena,
                    .text = text,
                    .details_json = details_json,
                    .ctx = host.renderContext(),
                };
                if (renderWithin(host.vm, ResultShow, ResultShow.body, &show)) {
                    result.summary = show.shown.summary;
                    result.body = show.shown.body;
                } else |_| host.showLine(
                    .err,
                    renderFailure(arena, self.tool.name, "renderresult", host.vm.takeMessage()),
                );
            },
            .tool => |found| if (!is_error) {
                const render = found.render_result.?;
                const shown = render(found, arena, text, details_json) catch tools.RenderedResult{};
                result.summary = shown.summary;
                result.body = shown.body;
            },
            .none => {},
        }
        result.body = tools.withImages(arena, result.body, result.images, text) catch result.body;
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
    ctx: tools.RenderContext,
    shown: tools.RenderedResult = .{},

    fn body(vm: *lua.Vm, self: *ResultShow) void {
        const state = vm.state;
        _ = c.lua_rawgeti(state, c.LUA_REGISTRYINDEX, self.function);
        pushBase(state, self.host, renderBase(self.ctx), 1);
        setTools(state, self.host, self.of, .render_result);
        const result: std.json.Value = if (self.details_json.len == 0)
            .{ .string = self.text }
        else
            jsonOrNull(state, self.arena, self.details_json);
        c.lua_createtable(state, 0, 2);
        setString(state, "output", self.text);
        lua.pushJson(state, result);
        c.lua_setfield(state, -2, "result");
        c.lua_callk(state, 2, 2, 0, null);
        const who = "renderresult";
        self.shown = .{
            .summary = returnedContent(state, self.arena, -2, who, .muted) orelse &.{},
            .body = returnedBody(state, self.arena, -1, who),
        };
    }
};

/// Reads the body returned by a render function at `index`: nil, a text
/// segment (string or spans), or a list of `jig.Part` tables.
fn returnedBody(
    state: State,
    arena: Allocator,
    index: c_int,
    comptime who: []const u8, // ziglint-ignore: Z023
) tools.content.Body {
    const abs = c.lua_absindex(state, index);
    switch (c.lua_type(state, abs)) {
        c.LUA_TNIL => return &.{},
        c.LUA_TSTRING, c.LUA_TNUMBER => {
            const text = arena.dupe(u8, lua.string(state, abs).?) catch outOfMemory(state);
            return tools.content.plainBody(arena, text) catch outOfMemory(state);
        },
        c.LUA_TTABLE => {
            return lua.read(state, lua_parts.Body, arena, abs, .{ .setting = who }).parts;
        },
        else => lua.raise(state, who ++ " must return text, body parts, or nil", .{}),
    }
}

fn pushBody(state: State, arena: Allocator, body: tools.content.Body) void {
    if (body.len == 0) return c.lua_pushnil(state);
    lua_parts.push(state, arena, body);
}

/// A copy of the text that a render function returned at `index`: a string
/// in `role`, a span or a list of spans. Null for nil; raises for another type.
fn returnedContent(
    state: State,
    arena: Allocator,
    index: c_int,
    comptime who: []const u8, // ziglint-ignore: Z023
    role: tools.content.Role,
) ?tools.content.Content {
    switch (c.lua_type(state, index)) {
        c.LUA_TNIL => return null,
        c.LUA_TSTRING, c.LUA_TNUMBER => {
            const text = arena.dupe(u8, lua.string(state, index).?) catch outOfMemory(state);
            return tools.content.role(arena, text, role) catch outOfMemory(state);
        },
        c.LUA_TTABLE => return lua.read(state, lua_ui.Segment, arena, index, .{ .setting = who }).spans,
        else => lua.raise(state, who ++ " must return text or nil", .{}),
    }
}

/// Renderers of a tool: its own, or for an extending Lua tool without them
/// those of its `extends` base chain.
const Renderer = union(enum) {
    lua: struct { function: c_int, of: *const tools.Tool },
    tool: *const tools.Tool,
    none,

    fn of(comptime field: []const u8, target: *const tools.Tool) Renderer {
        var at: ?*const tools.Tool = target;
        while (at) |found| {
            if (luaTool(found)) |lua_tool| {
                if (@field(lua_tool, field)) |function| return .{ .lua = .{ .function = function, .of = found } };
                at = lua_tool.base;
            } else return if (@field(found, field) != null) .{ .tool = found } else .none;
        }
        return .none;
    }
};

fn luaTool(of: *const tools.Tool) ?*const LuaTool {
    return if (of.advance == runTool) @ptrCast(@alignCast(of.ctx.?)) else null;
}

fn renderFailure(
    arena: Allocator,
    name: []const u8,
    comptime function: []const u8, // ziglint-ignore: Z023
    message: []const u8,
) []const u8 {
    return arena.print(
        "the tool {s} failed in " ++ function ++ ": {s}",
        .{ name, message },
    ) catch "a tool failed in " ++ function;
}

fn runTool(
    self: *const tools.Tool,
    ctx: tools.Context,
    arena: Allocator,
    args: []const u8,
    saved: ?[]const u8,
) tools.Result {
    const lt = luaTool(self) orelse unreachable;
    if (ctx.call.written) |shared| return dispatchStep(self, ctx, arena, args, saved, shared);
    var output = CallOutput.init(lt.host.gpa, arena, ctx) catch return tools.fail(arena, "out of memory", .{});
    defer output.deinit();
    if (ctx.call.saved_output) |saved_out| {
        output.restore(arena, saved_out) catch return tools.fail(arena, "out of memory", .{});
    }
    return dispatchStep(self, ctx, arena, args, saved, &output);
}

fn dispatchStep(
    self: *const tools.Tool,
    ctx: tools.Context,
    arena: Allocator,
    args: []const u8,
    saved: ?[]const u8,
    written: *CallOutput,
) tools.Result {
    var target = self;
    while (luaTool(target)) |lt| {
        if (lt.advance) |function| return runStep(self, target, function, saved, ctx, arena, args, written);
        target = lt.base orelse unreachable;
    }
    var result = target.evaluate(ctx, arena, args, saved);
    if (result.next != null) {
        if (ctx.call.written == null) result.saved_output = written.save(arena) catch
            return tools.fail(arena, "out of memory", .{});
        if (!ctx.call.automatic or !result.has_result) return result;
    } else if (ctx.call.written == null and saved != null and !written.isEmpty()) {
        const text = written.finish(arena, result.text) catch return tools.fail(arena, "out of memory", .{});
        result.text = text.all;
        result.rest = result.rest orelse text.rest;
        result.spilled = text.spilled orelse result.spilled;
    }
    return renderNative(self, ctx, arena, result);
}

/// Runs one step of a call of `self` with the Lua `function` of `exec_of`.
fn runStep(
    self: *const tools.Tool,
    exec_of: *const tools.Tool,
    function: c_int,
    state_json: ?[]const u8,
    ctx: tools.Context,
    arena: Allocator,
    input_json: []const u8,
    written: *CallOutput,
) tools.Result {
    const host = luaTool(self).?.host;
    var output_scratch: std.heap.ArenaAllocator = .init(host.gpa);
    defer output_scratch.deinit();
    var run: ToolRun = .{
        .host = host,
        .tool = self,
        .exec_of = exec_of,
        .function = function,
        .state_json = state_json,
        .arena = arena,
        .input_json = input_json,
        .running = .{
            .ctx = ctx,
            .arena = arena,
            .written = written,
            .output_scratch = &output_scratch,
        },
        .shared = ctx.call.written != null,
    };
    defer run.running.watched.deinit(host.gpa);
    var work: Host.Job = undefined;
    work.init(host, .task, ctx.call.abort);
    defer work.deinit();
    work.running = &run.running;
    work.request.ctx = &run;
    work.request.start = ToolRun.start;
    work.request.finish = ToolRun.finish;
    host.lua_actor.call(&work.request);
    return if (ctx.call.restart != null and ctx.call.restart.?.didYield())
        tools.Result{ .text = "" }
    else if (work.request.failure) |failure|
        run.failed(failure)
    else if (run.problem) |problem|
        tools.fail(arena, "{s}: {s}", .{ self.name, problem })
    else
        run.result;
}

/// `result` of a native tool, shown with the Lua `renderresult` of `self`.
fn renderNative(self: *const tools.Tool, ctx: tools.Context, arena: Allocator, given: tools.Result) tools.Result {
    const host = luaTool(self).?.host;
    var result = given;
    switch (Renderer.of("render_result", self)) {
        .lua => |renderer| {
            var show: ResultShow = .{
                .host = host,
                .function = renderer.function,
                .of = renderer.of,
                .arena = arena,
                .text = result.text,
                .details_json = result.details_json,
                .ctx = .{
                    .cwd = ctx.env.metadata.cwd orelse "",
                    .session = ctx.env.metadata.session,
                    .tools = if (ctx.runtime) |rt| rt.tools else null,
                },
            };
            var work: Host.Job = undefined;
            work.init(host, .render, null);
            defer work.deinit();
            work.rendering = .{ .ctx = show.ctx };
            if (host.runBody(&work, ResultShow, ResultShow.body, &show)) {
                result.summary = show.shown.summary;
                const body = show.shown.body;
                result.body = tools.withImages(arena, body, result.images, result.text) catch body;
            } else |_| if (work.request.stopped != .interrupted) {
                host.showLine(.err, renderFailure(arena, self.name, "renderresult", work.message()));
            }
        },
        else => {},
    }
    return result;
}

fn renderBase(ctx: tools.RenderContext) tools.Context.Metadata {
    return .{ .cwd = if (ctx.cwd.len > 0) ctx.cwd else null, .session = ctx.session };
}

const ctx_meta = "jig.ctx";
/// The key of the agent id in a ctx table.
var ctx_agent_key: u8 = 0;

/// `ctx.fs`, `ctx.exec`, `ctx.emit`, `ctx.async`, `ctx.actions`, and
/// `ctx.calls`, made on first use, and `ctx.title`, read on each use.
fn ctxIndex(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    if (c.lua_type(state, 2) != c.LUA_TSTRING) return 0;
    const key = lua.string(state, 2).?;
    const is_calls = std.mem.eql(u8, key, "calls");
    if (is_calls or std.mem.eql(u8, key, "actions")) {
        if (c.lua_rawgetp(state, 1, &ctx_agent_key) != c.LUA_TSTRING) return 0;
        const agent = lua.string(state, -1).?;
        if (is_calls) pushCalls(state, Host.of(state), agent) else pushActions(state, Host.of(state), agent);
        c.lua_pushvalue(state, 2);
        c.lua_pushvalue(state, -2);
        c.lua_rawset(state, 1);
        return 1;
    }
    if (std.mem.eql(u8, key, "title")) {
        if (c.lua_rawgetp(state, 1, &ctx_agent_key) != c.LUA_TSTRING) return 0;
        const host = Host.of(state);
        const agent = lua.string(state, -1) orelse return 0;
        const title = if (host.core.title) |get_title|
            get_title(host.core.ctx, host.jobArena(), agent)
        else
            "";
        lua.pushString(state, title);
        return 1;
    }
    if (std.mem.eql(u8, key, "emit")) {
        const host = Host.of(state);
        c.lua_pushlightuserdata(state, host);
        c.lua_pushvalue(state, 1);
        c.lua_pushcclosure(state, ctxEmit, 2);
        c.lua_pushvalue(state, 2);
        c.lua_pushvalue(state, -2);
        c.lua_rawset(state, 1);
        return 1;
    }
    if (std.mem.eql(u8, key, "async")) {
        const host = Host.of(state);
        _ = c.lua_rawgetp(state, 1, &ctx_agent_key);
        const agent = lua.string(state, -1);
        c.lua_createtable(state, 0, 5);
        setAgentClosure(state, host, agent, ctxAsyncStart, "start");
        _ = c.lua_rawgetp(state, c.LUA_REGISTRYINDEX, &async_key);
        for ([_][:0]const u8{ "all", "race", "timeout", "waitany" }) |name| {
            _ = c.lua_getfield(state, -1, name);
            c.lua_setfield(state, -3, name);
        }
        c.lua_settop(state, -2);
        c.lua_pushvalue(state, 2);
        c.lua_pushvalue(state, -2);
        c.lua_rawset(state, 1);
        return 1;
    }
    const is_fs = std.mem.eql(u8, key, "fs");
    if (!is_fs and !std.mem.eql(u8, key, "exec")) return 0;
    lua.pushString(state, "cwd");
    if (c.lua_rawget(state, 1) != c.LUA_TSTRING) return 0;
    const cwd = c.lua_gettop(state);
    const host = Host.of(state);
    if (is_fs) {
        c.lua_createtable(state, 0, library.fs_functions.len);
        inline for (library.fs_functions) |entry| {
            c.lua_pushlightuserdata(state, host);
            c.lua_pushvalue(state, cwd);
            c.lua_pushcclosure(state, entry[1], 2);
            c.lua_setfield(state, -2, entry[0]);
        }
    } else {
        c.lua_pushlightuserdata(state, host);
        c.lua_pushvalue(state, cwd);
        c.lua_pushcclosure(state, library.exec, 2);
    }
    c.lua_pushvalue(state, 2);
    c.lua_pushvalue(state, -2);
    c.lua_rawset(state, 1);
    return 1;
}

/// Pushes the common hook context to the top of the stack.
fn pushBase(state: State, host: *const Host, run: tools.Context.Metadata, more: c_int) void {
    c.lua_createtable(state, 0, 12 + more);
    _ = c.lua_getfield(state, c.LUA_REGISTRYINDEX, ctx_meta);
    _ = c.lua_setmetatable(state, -2);
    const now_ms: i64 = if (host.now_ms) |clock|
        clock.load(.monotonic)
    else
        @intCast(@divTrunc(Io.Clock.real.now(host.io).nanoseconds, std.time.ns_per_ms));
    pushNow(state, now_ms);
    setString(state, "cwd", run.cwd orelse host.cwd);
    if (run.session) |session| if (session.len > 0) setString(state, "session", session);
    bindContextMethods(state, host, run);
    const agent_id = run.agent_id orelse return;
    if (host.job()) |work| if (work.agent == null) {
        work.agent = work.scratch.allocator().dupe(u8, agent_id) catch outOfMemory(state);
    };
    lua.pushString(state, agent_id);
    c.lua_rawsetp(state, -2, &ctx_agent_key);
    const arena = @constCast(host).jobArena();
    if (run.agent) |agent| {
        pushAgent(state, arena, agent, run);
        c.lua_setfield(state, -2, "agent");
    }
    setAgentClosure(state, host, agent_id, ctxAfter, "after");
    if (run.model) |model| {
        setString(state, "model", model);
        if (run.thinking) |level| setString(state, "thinking", level);
    }
}

fn bindContextMethods(state: State, host: *const Host, run: tools.Context.Metadata) void {
    const agent_id = run.agent_id;
    setAgentClosure(state, host, agent_id, ctxSet, "set");
    setAgentClosure(state, host, agent_id, ctxPost, "post");
    setAgentClosure(state, host, agent_id, ctxCompact, "compact");
    setAgentClosure(state, host, agent_id, ctxSpawn, "spawn");
    setAgentClosure(state, host, agent_id, ctxWait, "wait");
    setAgentClosure(state, host, agent_id, ctxInterrupt, "interrupt");
    setAgentClosure(state, host, agent_id, ctxStop, "stop");
}

fn setAgentClosure(
    state: State,
    host: *const Host,
    agent_id: ?[]const u8,
    func: c.lua_CFunction,
    name: [:0]const u8,
) void {
    c.lua_pushlightuserdata(state, @constCast(host));
    if (agent_id) |id| lua.pushString(state, id) else c.lua_pushnil(state);
    c.lua_pushcclosure(state, func, 2);
    c.lua_setfield(state, -2, name);
}

/// `ctx.compact(options?)`: queues a compaction of this agent's tree.
fn ctxCompact(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    const host: *Host = @ptrCast(@alignCast(c.lua_touserdata(state, c.lua_upvalueindex(1))));
    const CompactFields = struct { instructions: lua.Text = .{} };
    const fields = lua.read(state, ?CompactFields, host.jobArena(), 1, .{ .call = "ctx.compact" }) orelse
        CompactFields{};
    const agent = lua.string(state, c.lua_upvalueindex(2)) orelse {
        c.lua_pushboolean(state, 0);
        return 1;
    };
    const compact = host.core.compact orelse {
        c.lua_pushboolean(state, 0);
        return 1;
    };
    const ok = compact(host.core.ctx, agent, fields.instructions.text);
    c.lua_pushboolean(state, if (ok) 1 else 0);
    return 1;
}

/// Keeps an agent in the tree until the callback that spawned it ends.
const SpawnHold = struct {
    owned: Host.Job.Owned = .{ .end = end },
    host: *Host,
    agent: []const u8,

    fn end(ptr: *Host.Job.Owned, _: Io) void {
        const self: *SpawnHold = @fieldParentPtr("owned", ptr);
        const release = self.host.core.release orelse return;
        release(self.host.core.ctx, self.agent);
    }
};

/// `ctx.spawn(options)`: spawns a child agent under this context's agent,
/// returning `{ agent }`, or nil and the error.
fn ctxSpawn(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    const host: *Host = @ptrCast(@alignCast(c.lua_touserdata(state, c.lua_upvalueindex(1))));
    const arena = host.jobArena();
    const request = lua.read(state, SpawnFields, arena, 1, .{ .call = "ctx.spawn" }).request(state, arena);
    const caller = lua.string(state, c.lua_upvalueindex(2));
    const spawn_fn = host.core.spawn orelse return pushFailure(state, "not spawned: no agent runs");
    const hold = arena.create(SpawnHold) catch outOfMemory(state);
    return switch (spawn_fn(host.core.ctx, arena, caller, request)) {
        .ok => |started| {
            hold.* = .{ .host = host, .agent = started.agent };
            host.own(&hold.owned);
            c.lua_createtable(state, 0, 1);
            lua.pushString(state, started.agent);
            c.lua_setfield(state, -2, "agent");
            return 1;
        },
        .err => |msg| pushFailure(state, msg),
    };
}

const SpawnFields = struct {
    title: lua.Text,
    prompt: lua.Text,
    agent: ?lua.NonEmpty = null,
    cwd: ?lua.NonEmpty = null,
    vars: lua.Named(Variable) = .{},
    model: ?lua.NonEmpty = null,
    thinking: ?protocol.Level = null,
    limits: agents.WorkLimits = .{},
    ephemeral: bool = false,
    hidden: bool = false,

    const Variable = struct {
        /// Null for `jig.json.null`, which sets no variable.
        json: ?[]const u8,

        pub fn fromLua(reader: *lua.Reader, path: *const lua.Path, index: c_int) Variable {
            if (lua.isNull(reader.state, index)) return .{ .json = null };
            return .{ .json = reader.value(lua.Json, path, index).text };
        }
    };

    pub fn check(self: SpawnFields) ?[]const u8 {
        if (self.title.text.len == 0) return "title must not be empty";
        return if (self.prompt.text.len == 0) "prompt must not be empty" else null;
    }

    fn request(self: SpawnFields, state: State, arena: Allocator) Core.SpawnRequest {
        var vars: std.ArrayList(Core.InitialVar) = .empty;
        for (self.vars.items) |item| {
            const json = item.value.json orelse continue;
            vars.append(arena, .{ .name = item.name, .json = json }) catch outOfMemory(state);
        }
        return .{
            .title = self.title.text,
            .prompt = self.prompt.text,
            .agent = if (self.agent) |agent| agent.text else null,
            .cwd = if (self.cwd) |cwd| cwd.text else null,
            .vars = vars.items,
            .model = if (self.model) |model| model.text else null,
            .thinking = self.thinking,
            .limits = self.limits,
            .ephemeral = self.ephemeral,
            .hidden = self.hidden,
        };
    }
};

/// `ctx.wait(agent)`: waits until `agent` becomes quiescent and
/// returns how its work ended, or nil and the error. Yields the calling coroutine.
fn ctxWait(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    const host: *Host = @ptrCast(@alignCast(c.lua_touserdata(state, c.lua_upvalueindex(1))));
    const arena = host.jobArena();
    const target = lua.read(state, AgentId, arena, 1, .{ .setting = "ctx.wait: agent" }).id;
    if (!host.lua_actor.canWait(state)) {
        lua.raise(state, "ctx.wait: cannot wait here", .{});
    }
    const wait_fn = host.core.wait orelse return pushFailure(state, "not waited: no agent runs");
    const caller: ?[]const u8 = if (lua.string(state, c.lua_upvalueindex(2))) |id|
        arena.dupe(u8, id) catch outOfMemory(state)
    else
        null;

    const run = arena.create(AgentWaitRun) catch outOfMemory(state);
    run.* = .{
        .ctx = host.core.ctx,
        .wait_fn = wait_fn,
        .arena = arena,
        .caller = caller,
        .target = target,
        .abort = undefined,
        .cancel = null,
        .wait = .{ .ctx = run, .run = AgentWaitRun.run },
    };
    const current_cancel = host.vm.cancel;
    if (host.job()) |work| {
        if (work.running) |running| {
            run.abort = running.ctx.call.abort;
            run.cancel = current_cancel;
        } else if (work.request.abort) |hook_abort| {
            run.abort = hook_abort;
            run.cancel = current_cancel;
        } else {
            run.abort = current_cancel orelse &work.request.cancel;
        }
    } else {
        run.abort = &run.fallback_abort;
    }
    return host.lua_actor.wait(state, &run.wait, finishedAgentWait, @intCast(@intFromPtr(run)));
}

fn finishedAgentWait(state: ?State, _: c_int, context: c.lua_KContext) callconv(.c) c_int {
    const run: *AgentWaitRun = @ptrFromInt(@as(usize, @intCast(context)));
    return run.push(state.?);
}

const AgentWaitRun = struct {
    ctx: *anyopaque,
    wait_fn: *const fn (
        ctx: *anyopaque,
        arena: Allocator,
        from: ?[]const u8,
        target: []const u8,
        abort: *const Latch,
        cancel: ?*const Latch,
    ) Core.WaitResult,
    arena: Allocator,
    caller: ?[]const u8,
    target: []const u8,
    abort: *const Latch,
    cancel: ?*const Latch,
    fallback_abort: Latch = .{},
    result: Core.WaitResult = undefined,
    wait: LuaActor.Wait,

    fn run(raw: *anyopaque, _: Io) void {
        const self: *AgentWaitRun = @ptrCast(@alignCast(raw));
        self.result = self.wait_fn(self.ctx, self.arena, self.caller, self.target, self.abort, self.cancel);
    }

    fn push(self: *const AgentWaitRun, state: State) c_int {
        const outcome = switch (self.result) {
            .ended => |outcome| outcome,
            .err => |text| return pushFailure(state, text),
        };
        c.lua_createtable(state, 0, 4);
        setWorkEnd(state, outcome.end);
        setString(state, "text", outcome.text);
        if (outcome.problem.len > 0) setString(state, "error", outcome.problem);
        return 1;
    }
};

/// Sets `reason`, and `limit` when a limit ended the work, on the table on
/// top of the stack.
fn setWorkEnd(state: State, end: agents.WorkEnd) void {
    setString(state, "reason", @tagName(end));
    switch (end) {
        .limit => |kind| setString(state, "limit", @tagName(kind)),
        .completed, .failed, .stopped => {},
    }
}

/// `ctx.interrupt(options?)`: ends the current turn of `options.agent`
/// (defaulting to this context's agent), optionally with `options.reason`, and
/// returns the result text, or nil and the error.
fn ctxInterrupt(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    const host: *Host = @ptrCast(@alignCast(c.lua_touserdata(state, c.lua_upvalueindex(1))));
    const caller = lua.string(state, c.lua_upvalueindex(2));
    const arena = host.jobArena();
    const InterruptFields = struct { agent: ?AgentId = null, reason: lua.Text = .{} };
    const fields = lua.read(state, ?InterruptFields, arena, 1, .{ .call = "ctx.interrupt" }) orelse InterruptFields{};
    const target = if (fields.agent) |agent| agent.id else caller orelse
        return pushFailure(state, "not interrupted: no agent");
    const reason = if (fields.reason.text.len > 0) fields.reason.text else null;
    const interrupt = host.core.interrupt orelse return pushFailure(state, "not interrupted: no agent runs");
    const result = interrupt(host.core.ctx, arena, caller, target, reason);
    if (result.is_error) return pushFailure(state, result.text);
    lua.pushString(state, result.text);
    return 1;
}

/// `ctx.stop(options?)`: stops `options.agent` (defaulting to this context's
/// agent) and its jobs, returning the result text, or nil and the error.
fn ctxStop(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    const host: *Host = @ptrCast(@alignCast(c.lua_touserdata(state, c.lua_upvalueindex(1))));
    const caller = lua.string(state, c.lua_upvalueindex(2));
    const arena = host.jobArena();
    const StopFields = struct { agent: ?AgentId = null };
    const fields = lua.read(state, ?StopFields, arena, 1, .{ .call = "ctx.stop" }) orelse StopFields{};
    const target = if (fields.agent) |agent| agent.id else caller orelse
        return pushFailure(state, "not stopped: no agent");
    const stop = host.core.stop orelse return pushFailure(state, "not stopped: no agent runs");
    const result = stop(host.core.ctx, arena, caller, target);
    if (result.is_error) return pushFailure(state, result.text);
    lua.pushString(state, result.text);
    return 1;
}

const AgentId = library.AgentId;

/// `ctx.post{ name?, text?, data?, to?, visibility?, delivery? }`:
/// posts a session entry to one or more agents. Raises on invalid options;
/// returns `true` on delivery or `nil, err` when the entry cannot be delivered.
fn ctxPost(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    const host: *Host = @ptrCast(@alignCast(c.lua_touserdata(state, c.lua_upvalueindex(1))));
    const arena = host.jobArena();
    const caller = lua.string(state, c.lua_upvalueindex(2));
    const post = library.parsePost(state, "ctx.post", arena, caller, .{});
    const payload: Core.Sending.Payload = .{
        .name = post.name,
        .text = post.text,
        .data = post.data,
        .visibility = post.visibility,
        .wake = post.delivery != .@"defer",
        .origin = .extension,
    };
    const send = host.core.send orelse return pushFailure(state, "not sent: no agent runs");
    const result = send(host.core.ctx, arena, caller, post.to, &payload, post.delivery == .interrupt);
    return library.pushPostResult(state, result);
}

/// Pushes `result, err` for a tool call. `result` is the decoded result data,
/// or the text when there is none. A failure pushes nil.
fn pushResult(state: State, arena: Allocator, result: tools.Result) c_int {
    const text = if (result.is_error) result.failure() else result.text;
    if (!result.has_result and !result.is_error) {
        c.lua_pushnil(state);
        c.lua_pushnil(state);
    } else lua.pushToolResult(state, arena, text, result.details_json, result.is_error);
    return 2;
}

fn pushFailure(state: State, text: []const u8) c_int {
    c.lua_pushnil(state);
    lua.pushString(state, text);
    return 2;
}

/// `ctx.set(key, value)`: updates `"title"`, `"model"`, or `"thinking"` for the agent of the ctx.
fn ctxSet(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    const host: *Host = @ptrCast(@alignCast(c.lua_touserdata(state, c.lua_upvalueindex(1))));
    const agent = lua.string(state, c.lua_upvalueindex(2));
    const no_agent = "ctx.set: the context has no agent";
    if (c.lua_type(state, 1) != c.LUA_TSTRING) lua.raise(state, "ctx.set: key must be a string", .{});
    const key = lua.string(state, 1).?;
    if (std.mem.eql(u8, key, "title")) {
        const text: []const u8 = switch (c.lua_type(state, 2)) {
            c.LUA_TNIL, c.LUA_TNONE => "",
            c.LUA_TSTRING => lua.string(state, 2).?,
            else => lua.raise(state, "ctx.set: title must be a string or nil", .{}),
        };
        const set_title = host.core.set_title orelse return 0;
        set_title(host.core.ctx, agent orelse lua.raise(state, no_agent, .{}), text) catch |err| switch (err) {
            error.UnknownAgent => return 0,
            error.OutOfMemory => outOfMemory(state),
        };
        return 0;
    }
    if (std.mem.eql(u8, key, "activity")) {
        const text: []const u8 = switch (c.lua_type(state, 2)) {
            c.LUA_TNIL, c.LUA_TNONE => "",
            c.LUA_TSTRING => lua.string(state, 2).?,
            else => lua.raise(state, "ctx.set: activity must be a string or nil", .{}),
        };
        if (host.core.set_activity) |set_activity| {
            set_activity(host.core.ctx, agent orelse lua.raise(state, no_agent, .{}), text);
        } else if (host.job()) |work| {
            if (work.running) |running| {
                if (running.ctx.turn) |turn| {
                    if (turn.activity) |activity| activity.set(activity.ctx, text);
                }
            }
        }
        return 0;
    }
    var model: ?[]const u8 = null;
    var level: ?protocol.Level = null;
    if (std.mem.eql(u8, key, "model")) {
        if (c.lua_type(state, 2) != c.LUA_TSTRING) lua.raise(state, "ctx.set: model must be a string", .{});
        model = lua.string(state, 2).?;
    } else if (std.mem.eql(u8, key, "thinking")) {
        level = std.meta.stringToEnum(protocol.Level, lua.string(state, 2) orelse "") orelse
            lua.raise(state, "ctx.set: thinking must be one of off, low, medium, high, max", .{});
    } else {
        lua.raise(state, "ctx.set: unknown key {s}; expected title, activity, model, or thinking", .{key});
    }
    const set_selection = host.core.set_selection orelse lua.raise(state, "ctx.set: no session runs", .{});
    set_selection(host.core.ctx, agent orelse lua.raise(state, no_agent, .{}), model, level) catch |err| {
        const name = model orelse "";
        switch (err) {
            error.UnknownAgent => lua.raise(state, "ctx.set: the agent does not run any more", .{}),
            error.UnknownModel => lua.raise(state, "ctx.set: unknown model {s}", .{name}),
            error.AmbiguousModel => lua.raise(
                state,
                "ctx.set: the model {s} is in more than one provider; name it as provider/name",
                .{name},
            ),
            error.ProviderUnavailable => lua.raise(state, "ctx.set: the provider of {s} is not available", .{name}),
            error.NoModel => lua.raise(state, "ctx.set: no model can be used yet", .{}),
        }
    };
    return 0;
}

/// `jig.models.text(req)`: runs a one-shot text completion without tools or
/// agent history. Raises on bad arguments; returns `reply` or `nil, err`.
fn modelsText(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    const host = Host.of(state);
    const arena = host.jobArena();
    var req = library.parseModelTextRequest(state, 1, arena);

    const chat_fn = host.core.chat orelse {
        c.lua_pushnil(state);
        lua.pushString(state, "no session runs");
        return 2;
    };

    req.agent = if (host.job()) |work| work.agent else null;
    req.abort = host.vm.abort;
    req.cancel = host.vm.cancel;

    const run = arena.create(ModelChatRun) catch outOfMemory(state);
    run.* = .{
        .ctx = host.core.ctx,
        .chat = chat_fn,
        .arena = arena,
        .req = req,
        .wait = .{ .ctx = run, .run = ModelChatRun.run },
    };
    if (host.lua_actor.canWait(state)) {
        return host.lua_actor.wait(state, &run.wait, finishedModelChat, @intCast(@intFromPtr(run)));
    }
    run.outcome = chat_fn(host.core.ctx, arena, run.req);
    return run.push(state);
}

/// `jig.models.transcribe(req)`: transcribes audio on a configured transcription
/// model. Raises on bad arguments; returns `reply` or `nil, err`.
fn modelsTranscribe(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null orelse return 0;
    const host = Host.of(state);
    const arena = host.jobArena();
    var req = library.parseModelTranscribeRequest(state, 1, arena);

    const transcribe_fn = host.core.transcribe orelse {
        c.lua_pushnil(state);
        lua.pushString(state, "no session runs");
        return 2;
    };

    req.abort = host.vm.abort;
    req.cancel = host.vm.cancel;

    const run = arena.create(ModelTranscribeRun) catch outOfMemory(state);
    run.* = .{
        .ctx = host.core.ctx,
        .transcribe = transcribe_fn,
        .arena = arena,
        .req = req,
        .wait = .{ .ctx = run, .run = ModelTranscribeRun.run },
    };
    if (host.lua_actor.canWait(state)) {
        return host.lua_actor.wait(state, &run.wait, finishedModelTranscribe, @intCast(@intFromPtr(run)));
    }
    run.outcome = transcribe_fn(host.core.ctx, arena, run.req);
    return run.push(state);
}

/// `jig.models.classify(req)`: answers questions about an input on a classifier
/// model. Raises on bad arguments; returns `reply` or `nil, err`.
fn modelsClassify(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null orelse return 0;
    const host = Host.of(state);
    const arena = host.jobArena();
    const query = library.parseModelClassifyRequest(state, 1, arena);
    const classify_fn = host.core.classify orelse {
        c.lua_pushnil(state);
        lua.pushString(state, "no session runs");
        return 2;
    };
    const run = arena.create(ModelClassifyRun) catch outOfMemory(state);
    run.* = .{
        .ctx = host.core.ctx,
        .classify = classify_fn,
        .arena = arena,
        .req = .{
            .query = query,
            .agent = if (host.job()) |work| work.agent else null,
            .abort = host.vm.abort,
            .cancel = host.vm.cancel,
        },
        .wait = .{ .ctx = run, .run = ModelClassifyRun.run },
    };
    if (host.lua_actor.canWait(state)) {
        return host.lua_actor.wait(state, &run.wait, finishedModelClassify, @intCast(@intFromPtr(run)));
    }
    run.outcome = classify_fn(host.core.ctx, arena, run.req);
    return run.push(state);
}

fn finishedModelClassify(state_or_null: ?State, _: c_int, context: c.lua_KContext) callconv(.c) c_int {
    const state = state_or_null orelse return 0;
    const run: *ModelClassifyRun = @ptrFromInt(@as(usize, @intCast(context)));
    return run.push(state);
}

const ModelClassifyRun = struct {
    ctx: *anyopaque,
    classify: *const fn (
        ctx: *anyopaque,
        arena: Allocator,
        req: provider.ClassifyRequest,
    ) provider.ClassifyOutcome,
    arena: Allocator,
    req: provider.ClassifyRequest,
    outcome: provider.ClassifyOutcome = undefined,
    wait: LuaActor.Wait,

    fn run(ctx: *anyopaque, _: Io) void {
        const self: *ModelClassifyRun = @ptrCast(@alignCast(ctx));
        self.outcome = self.classify(self.ctx, self.arena, self.req);
    }

    fn push(self: *const ModelClassifyRun, state: State) c_int {
        library.pushClassifyOutcomePair(state, self.outcome);
        return 2;
    }
};

fn finishedModelTranscribe(state_or_null: ?State, _: c_int, context: c.lua_KContext) callconv(.c) c_int {
    const state = state_or_null orelse return 0;
    const run: *ModelTranscribeRun = @ptrFromInt(@as(usize, @intCast(context)));
    return run.push(state);
}

const ModelTranscribeRun = struct {
    ctx: *anyopaque,
    transcribe: *const fn (
        ctx: *anyopaque,
        arena: Allocator,
        req: provider.TranscribeRequest,
    ) provider.TranscribeOutcome,
    arena: Allocator,
    req: provider.TranscribeRequest,
    outcome: provider.TranscribeOutcome = undefined,
    wait: LuaActor.Wait,

    fn run(ctx: *anyopaque, _: Io) void {
        const self: *ModelTranscribeRun = @ptrCast(@alignCast(ctx));
        self.outcome = self.transcribe(self.ctx, self.arena, self.req);
    }

    fn push(self: *const ModelTranscribeRun, state: State) c_int {
        library.pushTranscribeOutcomePair(state, self.outcome);
        return 2;
    }
};

/// `jig.models.list()`: returns read-only metadata for available models.
fn modelsList(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    const host = Host.of(state);
    const list_fn = host.core.list_models orelse {
        lua.createArray(state, 0);
        return 1;
    };
    const items = list_fn(host.core.ctx, host.jobArena()) catch outOfMemory(state);
    library.pushModelList(state, items);
    return 1;
}

fn finishedModelChat(state: ?State, _: c_int, context: c.lua_KContext) callconv(.c) c_int {
    const run: *ModelChatRun = @ptrFromInt(@as(usize, @intCast(context)));
    return run.push(state.?);
}

const ModelChatRun = struct {
    ctx: *anyopaque,
    chat: *const fn (ctx: *anyopaque, arena: Allocator, req: provider.ChatRequest) provider.ChatOutcome,
    arena: Allocator,
    req: provider.ChatRequest,
    outcome: provider.ChatOutcome = undefined,
    wait: LuaActor.Wait,

    fn run(ctx: *anyopaque, _: Io) void {
        const self: *ModelChatRun = @ptrCast(@alignCast(ctx));
        self.outcome = self.chat(self.ctx, self.arena, self.req);
    }

    fn push(self: *const ModelChatRun, state: State) c_int {
        library.pushChatOutcomePair(state, self.outcome);
        return 2;
    }
};

/// Pushes a history page in a protected call, so that the caller can free the
/// page after a Lua error.
const HistoryPush = struct {
    arena: Allocator,
    page: Journal.HistoryPage,

    fn run(state_or_null: ?State) callconv(.c) c_int {
        const state = state_or_null orelse return 0;
        const self: *const HistoryPush = @ptrCast(@alignCast(c.lua_touserdata(state, 1)));
        library.pushHistoryPage(state, self.arena, self.page);
        return 2;
    }
};

/// `jig.history(opts?)`: reads one branch of an agent's history (or its
/// subtree with `include_children = true`) as plain tables and returns
/// `(entries, count)`, or `(nil, err)` when no session is active or
/// `opts.agent` is unknown.
fn jigHistory(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null orelse return 0;
    const host = Host.of(state);
    const job_arena = host.jobArena();
    const opts = library.parseHistoryOptions(state, job_arena, "jig.history");
    if (opts.include_children) {
        const read_subtree = host.core.read_subtree_history orelse {
            c.lua_pushnil(state);
            lua.pushString(state, "no active session");
            return 2;
        };
        const run = job_arena.create(HistorySubtreeRun) catch outOfMemory(state);
        run.* = .{
            .ctx = host.core.ctx,
            .read_subtree = read_subtree,
            .scratch = .init(host.gpa),
            .agent = opts.agent,
            .query = library.historyQuery(job_arena, opts, null, false) catch outOfMemory(state),
            .abort = host.vm.abort,
            .cancel = host.vm.cancel,
            .wait = .{ .ctx = run, .run = HistorySubtreeRun.run },
            .owned = .{ .end = HistorySubtreeRun.finishOwned },
        };
        host.own(&run.owned);
        if (host.lua_actor.canWait(state)) {
            return host.lua_actor.wait(state, &run.wait, finishedHistorySubtree, @intCast(@intFromPtr(run)));
        }
        HistorySubtreeRun.run(run, host.io);
        return run.push(state);
    }
    const read_history = host.core.read_history orelse {
        c.lua_pushnil(state);
        lua.pushString(state, "no active session");
        return 2;
    };
    const at_id: ?u32 = if (opts.at) |raw|
        std.fmt.parseInt(u32, raw, 10) catch {
            lua.createArray(state, 0);
            c.lua_pushinteger(state, 0);
            return 2;
        }
    else
        null;

    var pushed = true;
    const outcome: ?Host.CoreHooks.HistoryError = blk: {
        var scratch: std.heap.ArenaAllocator = .init(host.gpa);
        defer scratch.deinit();
        const arena = scratch.allocator();
        const query = library.historyQuery(arena, opts, at_id, false) catch |err| break :blk err;
        const page = (read_history(host.core.ctx, arena, opts.agent, query) catch |err| {
            break :blk err;
        }) orelse return pushMissingAgent(state, opts.agent);
        var push: HistoryPush = .{ .arena = arena, .page = page };
        c.lua_pushcclosure(state, HistoryPush.run, 0);
        c.lua_pushlightuserdata(state, &push);
        pushed = c.lua_pcallk(state, 1, 2, 0, 0, null) == c.LUA_OK;
        break :blk null;
    };
    if (!pushed) return c.lua_error(state);
    if (outcome) |err| switch (err) {
        error.OutOfMemory => outOfMemory(state),
        error.ReadFailed => lua.raise(state, "jig.history: cannot read session history", .{}),
        error.Canceled => lua.raise(state, "jig.history: canceled", .{}),
    };
    return 2;
}

fn finishedHistorySubtree(state_or_null: ?State, _: c_int, context: c.lua_KContext) callconv(.c) c_int {
    const run: *HistorySubtreeRun = @ptrFromInt(@as(usize, @intCast(context)));
    const state = state_or_null orelse {
        run.deinitScratch();
        return 0;
    };
    return run.push(state);
}

const HistorySubtreeRun = struct {
    ctx: *anyopaque,
    read_subtree: *const fn (
        ctx: *anyopaque,
        arena: Allocator,
        agent: ?[]const u8,
        query: Journal.HistoryQuery,
        abort: ?*const Latch,
        cancel: ?*const Latch,
    ) Host.CoreHooks.HistoryError!?Journal.HistoryPage,
    scratch: std.heap.ArenaAllocator,
    freed: bool = false,
    agent: ?[]const u8,
    query: Journal.HistoryQuery,
    abort: ?*const Latch,
    cancel: ?*const Latch,
    result: Host.CoreHooks.HistoryError!?Journal.HistoryPage = null,
    wait: LuaActor.Wait,
    owned: Host.Job.Owned,

    fn deinitScratch(self: *HistorySubtreeRun) void {
        if (self.freed) return;
        self.freed = true;
        self.scratch.deinit();
    }

    fn finishOwned(work: *Host.Job.Owned, _: Io) void {
        const self: *HistorySubtreeRun = @fieldParentPtr("owned", work);
        self.deinitScratch();
    }

    fn run(ctx: *anyopaque, _: Io) void {
        const self: *HistorySubtreeRun = @ptrCast(@alignCast(ctx));
        self.result = self.read_subtree(
            self.ctx,
            self.scratch.allocator(),
            self.agent,
            self.query,
            self.abort,
            self.cancel,
        );
    }

    fn push(self: *HistorySubtreeRun, state: State) c_int {
        const maybe_page = self.result catch |err| {
            self.deinitScratch();
            switch (err) {
                error.OutOfMemory => outOfMemory(state),
                error.ReadFailed => lua.raise(state, "jig.history: cannot read session history", .{}),
                error.Canceled => lua.raise(state, "jig.history: canceled", .{}),
            }
        };
        const page = maybe_page orelse {
            self.deinitScratch();
            return pushMissingAgent(state, self.agent);
        };
        library.pushHistoryPage(state, self.scratch.allocator(), page);
        self.deinitScratch();
        return 2;
    }
};

/// `ctx.tools.<name>.renderprogress(info)`: how the tool shows live progress `{ summary, progress }`.
fn renderToolProgress(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    const host = Host.of(state);
    const target, _ = methodOf(state);
    const work = host.job() orelse lua.raise(state, "ctx.tools works only while the call runs or shows", .{});
    if (work.running == null and work.rendering == null) {
        lua.raise(state, "ctx.tools works only while the call runs or shows", .{});
    }
    const arena = host.jobArena();
    c.luaL_checktype(state, 1, c.LUA_TTABLE);
    switch (Renderer.of("render_progress", target)) {
        .lua => |renderer| {
            _ = c.lua_rawgeti(state, c.LUA_REGISTRYINDEX, renderer.function);
            pushBase(state, host, renderBase(host.renderContext()), 1);
            setTools(state, host, renderer.of, .render_progress);
            c.lua_pushvalue(state, 1);
            c.lua_callk(state, 2, 1, 0, null);
            return 1;
        },
        .tool => |found| {
            const info: tools.ProgressInfo = .{
                .summary = stringField(state, arena, 1, "renderprogress", "summary", false) orelse "",
                .progress = stringField(state, arena, 1, "renderprogress", "progress", false) orelse "",
            };
            const shown = (found.render_progress.?(
                found,
                host.renderContext(),
                arena,
                info,
            ) catch outOfMemory(state)) orelse {
                c.lua_pushnil(state);
                return 1;
            };
            pushContent(state, shown);
            return 1;
        },
        .none => {
            c.lua_pushnil(state);
            return 1;
        },
    }
}

/// `jig.jobs.list(opts?)`: returns background job summaries for `opts.agent`
/// (default root) and optionally its descendants.
fn jobsList(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    const host = Host.of(state);
    const arena = host.jobArena();
    const opts = library.parseJobsListOptions(state, "jig.jobs.list", arena);
    if (host.core.list_jobs) |list_jobs| {
        const found = list_jobs(host.core.ctx, arena, opts.agent, opts.include_children) catch outOfMemory(state);
        const listed = found orelse return pushMissingAgent(state, opts.agent);
        lua.createArray(state, listed.len);
        for (listed, 1..) |summary, index| {
            library.pushJobInfo(state, arena, summary, null);
            c.lua_rawseti(state, -2, @intCast(index));
        }
        return 1;
    }
    const jobs = host.jobs orelse {
        c.lua_pushnil(state);
        lua.pushString(state, "no active session");
        return 2;
    };
    const agent = opts.agent orelse {
        c.lua_pushnil(state);
        lua.pushString(state, "no active session");
        return 2;
    };
    const listed = jobs.list(arena, agent) catch outOfMemory(state);
    lua.createArray(state, listed.len);
    for (listed, 1..) |summary, index| {
        library.pushJobInfo(state, arena, summary, null);
        c.lua_rawseti(state, -2, @intCast(index));
    }
    return 1;
}

/// `jig.jobs.get(id)`: returns one job by its core-wide unique `id`, including
/// its buffered `output`, or `nil` if unknown.
fn jobsGet(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    const host = Host.of(state);
    var is_int: c_int = 0;
    const raw = c.lua_tointegerx(state, 1, &is_int);
    if (is_int == 0) lua.raise(state, "jig.jobs.get: id must be an integer", .{});
    const arena = host.jobArena();
    if (host.core.get_job) |get_job| {
        if (raw < 1 or raw > std.math.maxInt(u32)) {
            c.lua_pushnil(state);
            return 1;
        }
        const found = (get_job(host.core.ctx, arena, @intCast(raw)) catch outOfMemory(state)) orelse {
            c.lua_pushnil(state);
            return 1;
        };
        library.pushJobInfo(state, arena, found.summary, found.output);
        return 1;
    }
    const jobs = host.jobs orelse {
        c.lua_pushnil(state);
        lua.pushString(state, "no active session");
        return 2;
    };
    if (raw < 1 or raw > std.math.maxInt(u32)) {
        c.lua_pushnil(state);
        return 1;
    }
    const found = (jobs.inspectById(arena, @intCast(raw)) catch outOfMemory(state)) orelse {
        c.lua_pushnil(state);
        return 1;
    };
    library.pushJobInfo(state, arena, found.summary, found.output);
    return 1;
}

fn pushMissingAgent(state: State, agent: ?[]const u8) c_int {
    c.lua_pushnil(state);
    if (agent) |id| {
        if (id.len > 0) {
            const msg = Host.of(state).jobArena().print("unknown agent {s}", .{id}) catch outOfMemory(state);
            lua.pushString(state, msg);
            return 2;
        }
    }
    lua.pushString(state, "unknown agent");
    return 2;
}

/// Pushes a new table with the fields of `agent`.
fn pushAgent(state: State, arena: Allocator, agent: *const agents.Definition, run: tools.Context.Metadata) void {
    lua.push(state, .{
        .id = run.agent_id,
        .parent = run.parent,
        .name = agent.name,
        .description = agent.description,
        .tools = if (agent.tools) |items| lua.dottedToolNames(arena, items) catch outOfMemory(state) else null,
        .without = lua.dottedToolNames(arena, agent.without) catch outOfMemory(state),
        .model = agent.model,
        .thinking = agent.thinking,
        .limits = agent.limits,
    });
}

/// Sets `now` of the table on top of the stack: Unix time in seconds.
fn pushNow(state: State, ms: i64) void {
    c.lua_pushnumber(state, @as(f64, @floatFromInt(ms)) / std.time.ms_per_s);
    c.lua_setfield(state, -2, "now");
}

/// `ctx.progress(text)`: reports live one-line progress for this running call.
fn setProgress(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    const host = Host.of(state);
    const tool_name = lua.string(state, c.lua_upvalueindex(2)).?;
    const expected_id: u64 = @bitCast(c.lua_tointegerx(state, c.lua_upvalueindex(3), null));
    const text: []const u8 = switch (c.lua_type(state, 1)) {
        c.LUA_TNIL, c.LUA_TNONE => "",
        c.LUA_TSTRING => lua.string(state, 1).?,
        else => lua.raise(state, "ctx.progress: text must be a string or nil", .{}),
    };
    const work = host.job() orelse lua.raise(state, "ctx.progress: tool call is no longer running", .{});
    const running = work.running orelse lua.raise(state, "ctx.progress: tool call is no longer running", .{});
    if (running.run_id != expected_id) {
        lua.raise(state, "ctx.progress: tool call is no longer running", .{});
    }
    running.ctx.setProgress(tool_name, text);
    return 0;
}

/// `ctx.output(value)`: appends a value to this running call's output.
/// Text is appended as it is and any other value as JSON.
fn writeOutput(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null orelse return 0;
    const host = Host.of(state);
    const expected_id: u64 = @bitCast(c.lua_tointegerx(state, c.lua_upvalueindex(2), null));
    const work = host.job() orelse lua.raise(state, "ctx.output: tool call is no longer running", .{});
    const running = work.running orelse lua.raise(state, "ctx.output: tool call is no longer running", .{});
    const written = running.written orelse lua.raise(state, "ctx.output: tool call is no longer running", .{});
    if (running.run_id != expected_id) lua.raise(state, "ctx.output: tool call is no longer running", .{});
    c.luaL_checkany(state, 1);
    const callback = running.ctx.call.callback orelse {
        const scratch = running.output_scratch orelse
            lua.raise(state, "ctx.output: tool call is no longer running", .{});
        _ = scratch.reset(.{ .retain_with_limit = 64 * 1024 });
        const arena = scratch.allocator();
        const is_text = c.lua_type(state, 1) == c.LUA_TSTRING;
        const text = if (is_text) lua.string(state, 1) orelse "" else encode(state, arena, 1, "ctx.output");
        written.write(text) catch outOfMemory(state);
        return 0;
    };
    if (!host.lua_actor.canWait(state)) {
        lua.raise(state, "ctx.output: cannot yield inside a coroutine", .{});
    }
    const arena = host.jobArena();
    const is_text = c.lua_type(state, 1) == c.LUA_TSTRING;
    const text = if (is_text) lua.string(state, 1) orelse "" else encode(state, arena, 1, "ctx.output");
    const json = if (is_text) encode(state, arena, 1, "ctx.output") else text;
    const passing = arena.create(PassedOutput) catch outOfMemory(state);
    passing.* = .{
        .callback = callback,
        .json = json,
        .wait = .{ .ctx = passing, .run = PassedOutput.run },
    };
    written.add(text, "") catch outOfMemory(state);
    return host.lua_actor.wait(
        state,
        &passing.wait,
        PassedOutput.passed,
        @intCast(@intFromPtr(passing)),
    );
}

/// One `ctx.output` value forwarded to the caller's callback.
const PassedOutput = struct {
    callback: tools.Callback,
    json: []const u8,
    answer: tools.Callback.Answer = .aborted,
    wait: LuaActor.Wait,

    fn run(ctx: *anyopaque, _: Io) void {
        const self: *PassedOutput = @ptrCast(@alignCast(ctx));
        self.answer = self.callback.call(self.callback.ctx, self.json);
    }

    fn passed(state_or_null: ?State, _: c_int, context: c.lua_KContext) callconv(.c) c_int {
        const state = state_or_null orelse return 0;
        const self: *PassedOutput = @ptrFromInt(@as(usize, @intCast(context)));
        return switch (self.answer) {
            .more => 0,
            .done, .aborted => lua.raise(state, "interrupted", .{}),
        };
    }
};

/// The most calls of `ctx.tools` that run inside each other.
const max_nesting = 16;

/// The function of a tool that a context is for.
const Method = enum {
    execute,
    render_call,
    render_result,
    render_progress,

    fn name(self: Method) []const u8 {
        return switch (self) {
            .execute => "execute",
            .render_call => "rendercall",
            .render_result => "renderresult",
            .render_progress => "renderprogress",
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

fn pushMissing(state: State) ?[]const u8 {
    c.lua_pushnil(state);
    return null;
}

fn lookupName(
    state: State,
    host: *Host,
    comptime lookup: c.lua_CFunction,
    comptime count: c_int,
    own: ?*const tools.Tool,
    own_base: ?*const tools.Tool,
) ?[]const u8 {
    const key = lua.string(state, 2) orelse return pushMissing(state);
    const arena = host.jobArena();
    if (lua.string(state, c.lua_upvalueindex(count + 1))) |prefix|
        return arena.print("{s}__{s}", .{ prefix, key }) catch outOfMemory(state);
    if (std.mem.findScalar(u8, key, '.') != null)
        return protocol.internalToolName(arena, key) catch outOfMemory(state);
    if (std.mem.find(u8, key, "__") != null) return pushMissing(state);
    const has_ns = if (own) |tool_ptr|
        (tool_ptr.previous != null and registry.Registry.memberOf(tool_ptr.name, key)) or
            (if (own_base) |base| registry.Registry.memberOf(base.name, key) else false) or
            host.usableNamespace(arena, key)
    else
        hasNamespace(host, key);
    if (!has_ns) return key;
    c.lua_createtable(state, 0, 0);
    c.lua_createtable(state, 0, 1);
    inline for (1..count + 1) |i| c.lua_pushvalue(state, c.lua_upvalueindex(@as(c_int, i)));
    c.lua_pushvalue(state, 2);
    c.lua_pushcclosure(state, lookup, count + 1);
    c.lua_setfield(state, -2, "__index");
    _ = c.lua_setmetatable(state, -2);
    return null;
}

/// `ctx.tools.<name>`: the methods of the tool `name` when the call may use
/// it, else nil. The name of the tool itself returns the tool that it took
/// the place of, whose `execute` runs as part of the same call, without the
/// hooks again.
fn findTool(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    const host = Host.of(state);
    const own: *const tools.Tool = @ptrCast(@alignCast(c.lua_touserdata(state, c.lua_upvalueindex(2)).?));
    const own_base = if (luaTool(own)) |lt| lt.base else null;
    const method = c.lua_tointegerx(state, c.lua_upvalueindex(3), null);
    const name = lookupName(state, host, findTool, 3, own, own_base) orelse return 1;
    const found = found: {
        if (std.mem.eql(u8, name, own.name)) break :found own.previous;
        if (own_base) |base| if (std.mem.eql(u8, name, base.name)) break :found base;
        break :found host.usable(name);
    };
    const target = found orelse {
        c.lua_pushnil(state);
        return 1;
    };
    const is_base = target == own.previous or (own_base != null and target == own_base.?);
    c.lua_createtable(state, 0, 5);
    inline for (.{
        .{ "execute", executeTool },
        .{ "advance", advanceTool },
        .{ "rendercall", renderToolCall },
        .{ "renderresult", renderToolResult },
        .{ "renderprogress", renderToolProgress },
    }) |entry| {
        c.lua_pushlightuserdata(state, host);
        c.lua_pushlightuserdata(state, @constCast(target));
        c.lua_pushboolean(state, @intFromBool(is_base));
        c.lua_pushinteger(state, method);
        c.lua_pushcclosure(state, entry[1], 4);
        c.lua_setfield(state, -2, entry[0]);
    }
    return 1;
}

/// `ctx.tools.<name>.execute(args)`: runs the tool through the hooks, with
/// nothing of the call in a UI. Returns `result`, or `nil, err` when the
/// tool failed.
fn executeTool(state_or_null: ?State) callconv(.c) c_int {
    return invokeTool(state_or_null, false);
}

fn advanceTool(state_or_null: ?State) callconv(.c) c_int {
    return invokeTool(state_or_null, true);
}

fn invokeTool(state_or_null: ?State, manual: bool) c_int {
    const state = state_or_null.?;
    const host = Host.of(state);
    const target, const method = methodOf(state);
    if (method != .execute) {
        lua.raise(
            state,
            "ctx.tools.{s}.{s} works only in advance, not in {s}",
            .{ target.name, if (manual) "advance" else "execute", method.name() },
        );
    }
    const replaced = c.lua_toboolean(state, c.lua_upvalueindex(3)) != 0;
    const work = host.job() orelse lua.raise(state, "ctx.tools works only while the tool runs", .{});
    const running = work.running orelse lua.raise(state, "ctx.tools works only while the tool runs", .{});
    const rt = running.ctx.runtime orelse lua.raise(state, "ctx.tools works only while the tool runs", .{});
    var available = rt.tools orelse lua.raise(state, "ctx.tools works only while the tool runs", .{});
    if (!replaced) {
        if (available.depth == max_nesting) lua.raise(state, "ctx.tools.{s}: the calls nest too deep", .{target.name});
        available.depth += 1;
    }
    var ctx = running.ctx;
    ctx.runtime = rt.withTools(available);
    ctx.call = ctx.call.nestedCall();
    const route: Route = if (replaced) .itself else .through_hooks;
    if (!replaced) {
        ctx.call.hidden = true;
        ctx.call.call_summary = "";
        ctx.call.output = null;
        ctx.call.nested_seq = &work.nested_seq;
    }
    if (!manual) switch (c.lua_type(state, 2)) {
        c.LUA_TNONE, c.LUA_TNIL => {},
        c.LUA_TFUNCTION => {
            return Watching.start(state, work, ctx, target, route);
        },
        else => lua.raise(state, "ctx.tools.{s}: the callback must be a function", .{target.name}),
    };
    const current = host.lua_actor.running orelse lua.raise(state, "ctx.tools works only while the tool runs", .{});
    const call_arena = host.jobArena();
    const nested = call_arena.create(NestedCall) catch outOfMemory(state);
    nested.* = .{
        .target = target,
        .manual = manual,
        .saved = if (manual and c.lua_type(state, 2) > c.LUA_TNIL) encode(state, call_arena, 2, "advance") else null,
        .replaced = route,
        .ctx = ctx,
        .running = running,
        .arena = call_arena,
        .args = if (c.lua_type(state, 1) <= c.LUA_TNIL) "{}" else encode(state, call_arena, 1, "ctx.tools"),
        .wait = .{ .ctx = nested, .run = NestedCall.run },
    };
    if (current.parent != null) {
        nested.ctx.call.abort = &current.cancel;
    } else if (manual) {
        nested.ctx.call.checkpoint_wait = running.ctx.call.checkpoint_wait;
    }
    if (replaced and current.parent == null) nested.ctx.call.written = running.written;
    return host.lua_actor.wait(state, &nested.wait, executedTool, @intCast(@intFromPtr(nested)));
}

const Route = enum { itself, through_hooks };

/// A call of `ctx.tools` with a callback. The stack holds the arguments and
/// the callback while the call runs.
const Watching = struct {
    host: *Host,
    running: *Host.Running,
    watched: *WatchedCall,
    step: ?WatchedCall.Step = null,
    wait: LuaActor.Wait,

    fn start(state: State, work: *Host.Job, ctx: tools.Context, target: *const tools.Tool, route: Route) c_int {
        const running = work.running orelse lua.raise(state, "ctx.tools works only while the tool runs", .{});
        c.lua_settop(state, 2);
        if (!work.host.lua_actor.canWait(state)) {
            lua.raise(state, "ctx.tools.{s}: cannot wait here", .{target.name});
        }
        const current = work.host.lua_actor.running orelse
            lua.raise(state, "ctx.tools.{s}: cannot wait here", .{target.name});
        const arena = work.host.jobArena();
        const self = arena.create(Watching) catch outOfMemory(state);
        const args = if (c.lua_type(state, 1) <= c.LUA_TNIL)
            "{}"
        else
            encode(state, arena, 1, "ctx.tools");
        var call_ctx = ctx;
        const watched_list: *WatchedCall.List = if (current.parent != null) blk: {
            const task: *ChildTask = @fieldParentPtr("request", current);
            call_ctx.call.abort = &current.cancel;
            task.request.teardown = ChildTask.teardown;
            break :blk &task.watched;
        } else &running.watched;
        const watched = watched_list.open(work.host.gpa, call_ctx, .{
            .name = target.name,
            .args_json = args,
            .tool = target,
            .execute = switch (route) {
                .itself => runItself,
                .through_hooks => runThroughHooks,
            },
        }) catch |err| lua.raise(state, "cannot start the tool call: {t}", .{err});
        self.* = .{
            .host = work.host,
            .running = running,
            .watched = watched,
            .wait = .{ .ctx = self, .run = next },
        };
        return self.waitNext(state);
    }

    fn runItself(
        request: *const WatchedCall.Request,
        ctx: tools.Context,
        arena: Allocator,
    ) Allocator.Error!tools.Result {
        const target = request.tool orelse return tools.fail(arena, "unknown tool", .{});
        return registry.Registry.Forward.run(ctx, arena, target, request.args_json);
    }

    fn runThroughHooks(
        request: *const WatchedCall.Request,
        ctx: tools.Context,
        arena: Allocator,
    ) Allocator.Error!tools.Result {
        const target = request.tool orelse return tools.fail(arena, "unknown tool", .{});
        const rt = ctx.runtime orelse return tools.fail(arena, "tool calls are not available here", .{});
        const available = rt.tools orelse return tools.fail(arena, "tool calls are not available here", .{});
        return available.registry.callTool(ctx, arena, target, request.args_json);
    }

    fn waitNext(self: *Watching, state: State) c_int {
        c.lua_settop(state, 2);
        return self.host.lua_actor.wait(state, &self.wait, received, @intCast(@intFromPtr(self)));
    }

    /// Runs on another task while Lua waits.
    fn next(ctx: *anyopaque, _: Io) void {
        const self: *Watching = @ptrCast(@alignCast(ctx));
        _ = self.watched.caller_arena.reset(.{ .retain_with_limit = 64 * 1024 });
        self.step = self.watched.next(
            self.watched.caller_arena.allocator(),
            self.running.ctx.call.restart,
        ) catch null;
    }

    fn received(state_or_null: ?State, _: c_int, context: c.lua_KContext) callconv(.c) c_int {
        const state = state_or_null orelse return 0;
        const self: *Watching = @ptrFromInt(@as(usize, @intCast(context)));
        if (self.host.lua_actor.running) |req| {
            if (req.isCanceledTask()) {
                self.watched.cancel();
                self.host.vm.raiseIfStopped(state);
                lua.raise(state, "canceled", .{});
            }
        }
        const arena = self.watched.caller_arena.allocator();
        const step = self.step orelse {
            self.watched.cancel();
            outOfMemory(state);
        };
        switch (step) {
            .value => |json| {
                c.lua_pushvalue(state, 2);
                const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, json, .{}) catch |err| switch (err) {
                    error.OutOfMemory => {
                        self.watched.cancel();
                        outOfMemory(state);
                    },
                    else => std.json.Value.null,
                };
                lua.pushJson(state, parsed);
                const status = c.lua_pcallk(state, 1, 1, 0, context, answered);
                return answered(state, status, context);
            },
            .ended => |result| {
                const copy = owned.dupe(self.running.arena, result) catch outOfMemory(state);
                self.running.last = copy;
                return pushResult(state, self.host.jobArena(), copy);
            },
            .restarting => {
                self.watched.cancel();
                lua.raise(state, "restarting", .{});
            },
            .aborted => {
                self.watched.cancel();
                lua.raise(state, "interrupted", .{});
            },
        }
    }

    fn answered(state_or_null: ?State, status: c_int, context: c.lua_KContext) callconv(.c) c_int {
        const state = state_or_null orelse return 0;
        const self: *Watching = @ptrFromInt(@as(usize, @intCast(context)));
        if (status != c.LUA_OK and status != c.LUA_YIELD) {
            self.watched.cancel();
            return c.lua_error(state);
        }
        if (c.lua_type(state, -1) == c.LUA_TNIL) return self.waitNext(state);
        var problem: []const u8 = "";
        const arena = self.watched.caller_arena.allocator();
        const json = lua.toJson(arena, state, -1, &problem) catch |err| {
            self.watched.cancel();
            switch (err) {
                error.OutOfMemory => outOfMemory(state),
                error.Unsupported => lua.raise(state, "the callback's result: {s}", .{problem}),
            }
        };
        self.watched.finish(json) catch {
            self.watched.cancel();
            outOfMemory(state);
        };
        return self.waitNext(state);
    }
};

const NestedCall = struct {
    manual: bool,
    saved: ?[]const u8,
    target: *const tools.Tool,
    replaced: Route,
    ctx: tools.Context,
    running: *Host.Running,
    arena: Allocator,
    args: []const u8,
    result: tools.Result = undefined,
    wait: LuaActor.Wait,

    fn run(ctx: *anyopaque, _: Io) void {
        const self: *NestedCall = @ptrCast(@alignCast(ctx));
        const arena = self.arena;
        self.result = switch (self.replaced) {
            .itself => self.runItself(arena),
            .through_hooks => blk: {
                const rt = self.ctx.runtime orelse unreachable;
                const avail = rt.tools orelse unreachable;
                if (self.manual)
                    break :blk avail.registry.callStep(self.ctx, arena, self.target, self.args, self.saved);
                break :blk avail.registry.callTool(self.ctx, arena, self.target, self.args);
            },
        };
    }

    /// Runs the replaced tool, sharing this call's `CallOutput`. Tools that do
    /// not write into `CallOutput` themselves contribute their text once done.
    fn runItself(self: *NestedCall, arena: Allocator) tools.Result {
        if (self.manual) return self.target.evaluate(self.ctx, arena, self.args, self.saved);
        const written = self.ctx.call.written orelse return self.target.run(self.ctx, arena, self.args);
        const before_total = written.total;
        const before_note = written.note.items.len;
        const result = self.target.run(self.ctx, arena, self.args);
        const wrote_directly = written.total != before_total or written.note.items.len != before_note;
        if (!wrote_directly and !result.is_error and result.details_json.len > 0 and result.text.len > 0) {
            written.add(result.text, "") catch
                return tools.fail(arena, "out of memory", .{});
        }
        return result;
    }
};

fn executedTool(state_or_null: ?State, _: c_int, context: c.lua_KContext) callconv(.c) c_int {
    const state = state_or_null orelse return 0;
    const nested: *NestedCall = @ptrFromInt(@as(usize, @intCast(context)));
    const host = Host.of(state);
    if (host.lua_actor.running) |req| {
        if (req.isCanceledTask()) {
            host.vm.raiseIfStopped(state);
            lua.raise(state, "canceled", .{});
        }
    }
    if (nested.replaced != .itself) {
        if (nested.ctx.call.restart) |rp| if (rp.didYield()) {
            return lua.raise(state, "restarting", .{});
        };
    }
    const copy = owned.dupe(nested.running.arena, nested.result) catch outOfMemory(state);
    nested.running.last = copy;
    const count = pushResult(state, nested.arena, copy);
    if (!nested.manual) return count;
    if (copy.next) |next| {
        const parsed = std.json.parseFromSliceLeaky(std.json.Value, nested.arena, next, .{}) catch
            lua.raise(state, "ctx.tools.{s}.advance returned invalid state JSON", .{nested.target.name});
        lua.pushToolValue(state, parsed);
    } else c.lua_pushnil(state);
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
    const arena = host.jobArena();
    switch (Renderer.of("render_call", target)) {
        .lua => |renderer| {
            _ = c.lua_rawgeti(state, c.LUA_REGISTRYINDEX, renderer.function);
            pushBase(state, host, renderBase(host.renderContext()), 1);
            setTools(state, host, renderer.of, .render_call);
            c.lua_pushvalue(state, 1);
            c.lua_callk(state, 2, 2, 0, null);
            return 2;
        },
        .tool => |found| {
            const args = if (c.lua_type(state, 1) <= c.LUA_TNIL) "{}" else encode(state, arena, 1, who);
            const shown = (found.render_call.?(
                found,
                host.renderContext(),
                arena,
                args,
            ) catch outOfMemory(state)) orelse return 0;
            pushContent(state, shown.summary);
            pushBody(state, arena, shown.body);
            return 2;
        },
        .none => {
            const args = if (c.lua_type(state, 1) <= c.LUA_TNIL) "{}" else encode(state, arena, 1, who);
            pushContent(state, (rawCall(arena, args) catch outOfMemory(state)).summary);
            return 1;
        },
    }
}

/// `ctx.tools.<name>.renderresult(result)`: formats a tool result table
/// `{ result, output }`.
fn renderToolResult(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    const host = Host.of(state);
    const target, _ = methodOf(state);
    const who = "renderresult";
    const work = host.job() orelse lua.raise(state, "ctx.tools works only while the call runs or shows", .{});
    if (work.running == null and work.rendering == null) {
        lua.raise(state, "ctx.tools works only while the call runs or shows", .{});
    }
    const arena = host.jobArena();
    c.luaL_checktype(state, 1, c.LUA_TTABLE);
    switch (Renderer.of("render_result", target)) {
        .lua => |renderer| {
            _ = c.lua_rawgeti(state, c.LUA_REGISTRYINDEX, renderer.function);
            pushBase(state, host, renderBase(host.renderContext()), 1);
            setTools(state, host, renderer.of, .render_result);
            c.lua_pushvalue(state, 1);
            c.lua_callk(state, 2, 2, 0, null);
            return 2;
        },
        .tool => |found| {
            const text = stringField(state, arena, 1, who ++ ": result", "output", true).?;
            const details = blk: {
                const kind = c.lua_getfield(state, 1, "result");
                defer c.lua_settop(state, -2);
                break :blk switch (kind) {
                    c.LUA_TNIL, c.LUA_TNONE, c.LUA_TSTRING => "",
                    else => encode(state, arena, -1, who),
                };
            };
            const shown = found.render_result.?(found, arena, text, details) catch outOfMemory(state);
            pushShown(state, shown.summary);
            pushBody(state, arena, shown.body);
            return 2;
        },
        .none => {
            const text = stringField(state, arena, 1, who ++ ": result", "output", true).?;
            c.lua_pushnil(state);
            pushBody(state, arena, tools.content.plainBody(arena, text) catch outOfMemory(state));
            return 2;
        },
    }
}

/// `jig.tools.<name>`: `{ name, description, prompt, parameters, result,
/// visibility, background, annotations }` for the tool registered as `name`,
/// constructed fresh, or nil.
fn describeTool(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    const host = Host.of(state);
    const name = lookupName(state, host, describeTool, 1, null, null) orelse return 1;
    const found = host.registered(name);
    const described = found orelse {
        c.lua_pushnil(state);
        return 1;
    };
    const parameters = jsonOrNull(state, host.jobArena(), described.parameters_json);
    lua.push(state, .{
        .name = protocol.dottedToolName(host.jobArena(), described.name) catch outOfMemory(state),
        .description = described.description,
        .icon = described.icon,
        .prompt = described.prompt,
        .visibility = described.visibility,
        .background = described.background,
        .annotations = described.annotations,
    });
    lua.pushJson(state, parameters);
    c.lua_setfield(state, -2, "parameters");
    if (described.result_json.len > 0) {
        lua.pushJson(state, jsonOrNull(state, host.jobArena(), described.result_json));
        c.lua_setfield(state, -2, "result");
    }
    if (described.prompt_for != null) {
        var at: ?*const tools.Tool = described;
        while (at) |cur| {
            const lt = luaTool(cur) orelse break;
            if (lt.prompt) |ref| {
                _ = c.lua_rawgeti(state, c.LUA_REGISTRYINDEX, ref);
                c.lua_setfield(state, -2, "prompt");
                break;
            }
            at = lt.base;
        }
    }
    return 1;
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
        lua_ui.pushSpan(state, span);
        c.lua_rawseti(state, -2, @intCast(index));
    }
}

/// Runs a `jig.sandbox.commands` function on `LuaActor` with `{ command, args, cwd, call? }`.
const SandboxRun = struct {
    host: *Host,
    arena: Allocator,
    function: u32,
    check: runtime.Check,
    /// The agent whose call runs the command. Empty for none.
    agent: []const u8,
    decision: sandbox.Decision = undefined,
    wait: ?u32 = null,
    /// Dialog ID being validated alongside rules; closed if `readRules` raises.
    pending_dialog: ?u32 = null,
    answered: Io.Event = .unset,
    dialog_rules: sandbox.Spec = .{},

    fn start(ctx: *anyopaque, state: State) ?u16 {
        const self: *SandboxRun = @ptrCast(@alignCast(ctx));
        _ = c.lua_rawgeti(state, c.LUA_REGISTRYINDEX, self.function);
        const meta = self.host.metadataOf(self.arena, self.agent) catch outOfMemory(state);
        pushBase(state, self.host, meta, 0);
        lua.push(state, .{
            .command = self.check.command,
            .args = self.check.args,
            .cwd = self.check.cwd,
            .call = if (self.check.call > 0) std.math.cast(c.lua_Integer, self.check.call) else null,
        });
        return 2;
    }

    fn finish(ctx: *anyopaque, state: State, results: c_int) void {
        const self: *SandboxRun = @ptrCast(@alignCast(ctx));
        keepFirst(state, results);
        const top = c.lua_gettop(state);
        const who = self.arena.print("jig.sandbox.commands.{s}()", .{self.check.command}) catch outOfMemory(state);
        if (dialogId(state, top)) |id| {
            self.awaitDialogHandle(state, id, .{});
            return;
        }
        if (c.lua_type(state, top) == c.LUA_TTABLE) {
            _ = c.lua_rawgeti(state, top, 1);
            const first_dialog = dialogId(state, -1);
            c.lua_settop(state, -2);
            if (first_dialog) |id| {
                self.pending_dialog = id;
                const second = c.lua_rawgeti(state, top, 2);
                defer c.lua_settop(state, -2);
                const rules: sandbox.Spec = switch (second) {
                    c.LUA_TNIL => .{},
                    c.LUA_TTABLE => lua.read(state, Host.RuleFields, self.arena, -1, .{ .setting = who }).spec(),
                    else => lua.raise(state, "{s}: a dialog takes a table of rules after it", .{who}),
                };
                self.pending_dialog = null;
                self.awaitDialogHandle(state, id, rules);
                return;
            }
        }
        var reader: lua.Reader = .{ .state = state, .arena = self.arena };
        self.decision = Host.readDecision(&reader, &.{ .setting = who }, top, self.check.command, false);
    }

    fn awaitDialogHandle(self: *SandboxRun, state: State, id: u32, rules: sandbox.Spec) void {
        if (self.host.registerWait(state, id, "sandbox.commands", &self.answered)) |reason| {
            self.decision = .{ .deny = reason };
        } else {
            self.wait = id;
            self.dialog_rules = rules;
        }
    }
};

fn dialogId(state: State, index: c_int) ?u32 {
    if (c.lua_type(state, index) != c.LUA_TTABLE) return null;
    if (c.lua_getmetatable(state, index) == 0) return null;
    _ = c.luaL_getmetatable(state, dialog_meta);
    const matches = c.lua_rawequal(state, -1, -2) != 0;
    c.lua_settop(state, -3);
    if (!matches) return null;
    return lua_ui.handleId(state, index);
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
        pushBase(state, self.host, renderBase(self.ctx), 2);
        setTools(state, self.host, self.of, .render_call);
        c.lua_pushboolean(state, @intFromBool(self.ctx.partial));
        c.lua_setfield(state, -2, "partial");
        lua.pushJson(state, self.args);
        c.lua_callk(state, 2, 2, 0, null);
        const who = "rendercall";
        const summary = returnedContent(state, self.arena, -2, who, .normal) orelse return;
        self.shown = .{
            .summary = summary,
            .body = returnedBody(state, self.arena, -1, who),
        };
    }
};

fn showCall(
    self: *const tools.Tool,
    ctx: tools.RenderContext,
    arena: Allocator,
    args_json: []const u8,
) Allocator.Error!?tools.RenderedCall {
    const renderer = switch (Renderer.of("render_call", self)) {
        .lua => |renderer| renderer,
        .tool => |found| return found.render_call.?(found, ctx, arena, args_json),
        .none => return if (ctx.partial) .{ .summary = &.{} } else try rawCall(arena, args_json),
    };
    const host = luaTool(self).?.host;
    const args = std.json.parseFromSliceLeaky(std.json.Value, arena, args_json, .{}) catch {
        return if (ctx.partial) .{ .summary = &.{} } else try rawCall(arena, args_json);
    };
    var show: CallShow = .{
        .host = host,
        .function = renderer.function,
        .of = renderer.of,
        .ctx = ctx,
        .arena = arena,
        .args = args,
    };
    var work: Host.Job = undefined;
    work.init(host, .render, null);
    defer work.deinit();
    work.rendering = .{ .ctx = ctx };
    host.runBody(&work, CallShow, CallShow.body, &show) catch {
        if (ctx.partial) return .{ .summary = &.{} };
        if (work.request.stopped != .interrupted) {
            host.showLine(.err, renderFailure(arena, self.name, "rendercall", work.message()));
        }
        return try rawCall(arena, args_json);
    };
    return show.shown;
}

fn rawCall(arena: Allocator, args_json: []const u8) Allocator.Error!tools.RenderedCall {
    return .{ .summary = try tools.content.text(arena, args_json) };
}

const ProgressShow = struct {
    host: *const Host,
    function: c_int,
    of: *const tools.Tool,
    ctx: tools.RenderContext,
    arena: Allocator,
    info: tools.ProgressInfo,
    shown: ?tools.content.Content = null,

    fn body(vm: *lua.Vm, self: *ProgressShow) void {
        const state = vm.state;
        _ = c.lua_rawgeti(state, c.LUA_REGISTRYINDEX, self.function);
        pushBase(state, self.host, renderBase(self.ctx), 1);
        setTools(state, self.host, self.of, .render_progress);
        c.lua_createtable(state, 0, 2);
        setString(state, "summary", self.info.summary);
        setString(state, "progress", self.info.progress);
        c.lua_callk(state, 2, 1, 0, null);
        self.shown = returnedContent(state, self.arena, -1, "renderprogress", .normal);
    }
};

fn showProgress(
    self: *const tools.Tool,
    ctx: tools.RenderContext,
    arena: Allocator,
    info: tools.ProgressInfo,
) Allocator.Error!?tools.content.Content {
    const renderer = switch (Renderer.of("render_progress", self)) {
        .lua => |renderer| renderer,
        .tool => |found| return found.render_progress.?(found, ctx, arena, info),
        .none => return null,
    };
    const host = luaTool(self).?.host;
    var show: ProgressShow = .{
        .host = host,
        .function = renderer.function,
        .of = renderer.of,
        .ctx = ctx,
        .arena = arena,
        .info = info,
    };
    var work: Host.Job = undefined;
    work.init(host, .render, null);
    defer work.deinit();
    work.rendering = .{ .ctx = ctx };
    host.runBody(&work, ProgressShow, ProgressShow.body, &show) catch {
        if (work.request.stopped != .interrupted) {
            host.showLine(.err, renderFailure(arena, self.name, "renderprogress", work.message()));
        }
        return null;
    };
    return show.shown;
}

const PromptBuild = struct {
    function: c_int,
    arena: Allocator,
    offered: tools.Set,
    lines: []const []const u8 = &.{},

    fn body(vm: *lua.Vm, self: *PromptBuild) void {
        const state = vm.state;
        _ = c.lua_rawgeti(state, c.LUA_REGISTRYINDEX, self.function);
        c.lua_createtable(state, 0, 1);
        c.lua_createtable(state, 0, @intCast(@min(self.offered.count(), std.math.maxInt(c_int))));
        for (self.offered.keys(), self.offered.values()) |name, def| {
            c.luaL_checkstack(state, 4, "too many tools");
            lua.push(state, .{
                .description = def.description,
                .visibility = def.visibility,
                .background = def.background,
            });
            lua.setTool(state, protocol.dottedToolName(self.arena, name) catch outOfMemory(state));
        }
        c.lua_setfield(state, -2, "tools");
        c.lua_callk(state, 1, 1, 0, null);
        const top = c.lua_gettop(state);
        self.lines = lua.read(state, ?[]const []const u8, self.arena, top, .{ .setting = "prompt()" }) orelse &.{};
    }
};

fn buildPrompt(
    self: *const tools.Tool,
    arena: Allocator,
    base: []const []const u8,
    offered: tools.Set,
) Allocator.Error![]const []const u8 {
    var at: ?*const tools.Tool = self;
    while (at) |found| {
        if (luaTool(found)) |lt| {
            if (lt.prompt) |prompt_fn| {
                var build: PromptBuild = .{
                    .function = prompt_fn,
                    .arena = arena,
                    .offered = offered,
                };
                var work: Host.Job = undefined;
                work.init(lt.host, .render, null);
                defer work.deinit();
                lt.host.runBody(&work, PromptBuild, PromptBuild.body, &build) catch {
                    if (work.request.stopped != .interrupted) {
                        lt.host.showLine(.err, renderFailure(arena, self.name, "prompt", work.message()));
                    }
                    return base;
                };
                return build.lines;
            }
            at = lt.base;
        } else {
            const build = found.prompt_for orelse return base;
            return build(found, arena, base, offered);
        }
    }
    return base;
}

fn usage(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    const host = Host.of(state);
    const arena = host.jobArena();
    const opts = library.parseUsageOptions(state, "jig.usage", arena);
    const fill = host.core.fill_usage orelse {
        c.lua_pushnil(state);
        lua.pushString(state, "no active session");
        return 2;
    };
    var status: ui_status.Status = .{ .model = "", .cwd = "" };
    const found = fill(host.core.ctx, arena, opts.agent, &status, !opts.include_children) catch outOfMemory(state);
    if (!found) return pushMissingAgent(state, opts.agent);
    library.pushUsage(state, status);
    return 1;
}

const TimerRun = struct {
    host: *Host,
    id: u32,
    function: i32,
    agent_id: ?[]const u8 = null,
    arena: Allocator,

    fn start(ctx: *anyopaque, state: State) ?u16 {
        const self: *TimerRun = @ptrCast(@alignCast(ctx));
        if (!self.host.isTimerRunning(self.id)) return null;
        const meta: tools.Context.Metadata = if (self.agent_id) |owner| blk: {
            const get = self.host.core.agent_metadata orelse return null;
            break :blk (get(self.host.core.ctx, self.arena, owner) catch outOfMemory(state)) orelse return null;
        } else .{};
        _ = c.lua_rawgeti(state, c.LUA_REGISTRYINDEX, self.function);
        pushBase(state, self.host, meta, 0);
        return 1;
    }

    fn finish(_: *anyopaque, _: State, _: c_int) void {}
};

fn after(state_or_null: ?State) callconv(.c) c_int {
    return createTimer(state_or_null.?, false, null);
}

fn every(state_or_null: ?State) callconv(.c) c_int {
    return createTimer(state_or_null.?, true, null);
}

fn ctxAfter(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    const owner = lua.string(state, c.lua_upvalueindex(2)).?;
    return createTimer(state, false, owner);
}

fn parseTimerDelay(state: State, repeating: bool, who: []const u8) i96 {
    if (c.lua_type(state, 1) != c.LUA_TNUMBER) {
        lua.raise(state, "{s}: seconds must be a number", .{who});
    }
    const seconds = c.lua_tonumberx(state, 1, null);
    const valid = std.math.isFinite(seconds) and seconds <= 1e9 and
        (if (repeating) seconds > 0 else seconds >= 0);
    if (!valid) {
        if (repeating) lua.raise(state, "{s}: seconds must be a finite positive number", .{who});
        lua.raise(state, "{s}: seconds must be a finite non-negative number", .{who});
    }
    if (c.lua_type(state, 2) != c.LUA_TFUNCTION) {
        lua.raise(state, "{s}: callback must be a function", .{who});
    }
    const ns_f = seconds * @as(f64, @floatFromInt(std.time.ns_per_s));
    return @intFromFloat(@round(ns_f));
}

fn createTimer(state: State, repeating: bool, owner_agent: ?[]const u8) c_int {
    const host = Host.of(state);
    const who = if (owner_agent != null) "ctx.after" else if (repeating) "jig.every" else "jig.after";
    const delay_ns = parseTimerDelay(state, repeating, who);
    const interval_ns: ?i96 = if (repeating) @max(delay_ns, 1) else null;

    // Register the Lua callback ref before heap-duping `owner_agent` so a Lua
    // OOM longjmp in `luaL_ref` cannot leak the Zig allocation.
    c.lua_pushvalue(state, 2);
    const ref = c.luaL_ref(state, c.LUA_REGISTRYINDEX);
    const owned_agent: ?[]u8 = if (owner_agent) |owner| host.gpa.dupe(u8, owner) catch {
        c.luaL_unref(state, c.LUA_REGISTRYINDEX, ref);
        outOfMemory(state);
    } else null;

    const outcome: union(enum) { ok: u32, too_many, oom } = blk: {
        const guard = host.timers.lock(host.io);
        defer guard.unlock(host.io);
        const timers = guard.value;
        if (timers.phase == .stopping) break :blk .{ .ok = 0 };
        var active_count: u32 = 0;
        for (timers.entries.items) |timer| {
            if (timer.state == .armed or timer.state == .running) active_count += 1;
        }
        if (active_count >= max_timers) break :blk .too_many;
        const assigned = timers.next_id;
        timers.next_id = if (assigned == std.math.maxInt(u32)) 1 else assigned + 1;
        timers.entries.append(host.gpa, .{
            .id = assigned,
            .function = ref,
            .due = timers.now(host.io).addDuration(.{ .nanoseconds = delay_ns }),
            .interval_ns = interval_ns,
            .agent_id = owned_agent,
        }) catch break :blk .oom;
        break :blk .{ .ok = assigned };
    };
    const id = switch (outcome) {
        .ok => |assigned| blk: {
            if (assigned == 0) {
                if (owned_agent) |owner| host.gpa.free(owner);
                c.luaL_unref(state, c.LUA_REGISTRYINDEX, ref);
            }
            break :blk assigned;
        },
        .too_many => {
            if (owned_agent) |owner| host.gpa.free(owner);
            c.luaL_unref(state, c.LUA_REGISTRYINDEX, ref);
            lua.raise(state, "{s}: too many timers (limit {d})", .{ who, max_timers });
        },
        .oom => {
            if (owned_agent) |owner| host.gpa.free(owner);
            c.luaL_unref(state, c.LUA_REGISTRYINDEX, ref);
            outOfMemory(state);
        },
    };
    c.lua_createtable(state, 0, 1);
    c.lua_pushinteger(state, @intCast(id));
    c.lua_setfield(state, -2, "id");
    _ = c.luaL_getmetatable(state, timer_meta);
    _ = c.lua_setmetatable(state, -2);
    return 1;
}

fn timerId(state: State, index: c_int) u32 {
    if (c.lua_type(state, index) != c.LUA_TTABLE or c.lua_getmetatable(state, index) == 0) {
        lua.raise(state, "the handle of a timer is needed, as in timer:cancel()", .{});
    }
    _ = c.luaL_getmetatable(state, timer_meta);
    const matches = c.lua_rawequal(state, -1, -2) != 0;
    c.lua_settop(state, -3);
    if (!matches or c.lua_getfield(state, index, "id") != c.LUA_TNUMBER) {
        lua.raise(state, "the handle of a timer is needed, as in timer:cancel()", .{});
    }
    var is_int: c_int = 0;
    const raw = c.lua_tointegerx(state, -1, &is_int);
    c.lua_settop(state, -2);
    if (is_int == 0 or raw < 0 or raw > std.math.maxInt(u32)) {
        lua.raise(state, "the handle of a timer is needed, as in timer:cancel()", .{});
    }
    return @intCast(raw);
}

fn timerCancel(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    const host = Host.of(state);
    const id = timerId(state, 1);
    if (id == 0) return 0;

    var unref: i32 = c.LUA_NOREF;
    {
        const guard = host.timers.lock(host.io);
        defer guard.unlock(host.io);
        const entries = &guard.value.entries;
        for (entries.items, 0..) |*timer, idx| {
            if (timer.id != id) continue;
            switch (timer.state) {
                .armed => {
                    unref = timer.function;
                    if (timer.agent_id) |owner| host.gpa.free(owner);
                    _ = entries.swapRemove(idx);
                },
                .running => timer.state = .canceling,
                .canceling => {},
            }
            break;
        }
    }
    if (unref != c.LUA_NOREF) c.luaL_unref(state, c.LUA_REGISTRYINDEX, unref);
    return 0;
}

const BoundRun = struct {
    const Mode = enum { execute, options };

    host: *const Host,
    function: i32,
    args_json: []const u8,
    /// The agent that the action runs for.
    agent_id: []const u8,
    arena: Allocator,
    done: actions.Caller.Done,
    mode: Mode = .execute,
    result_json: []const u8 = "",

    fn start(ctx: *anyopaque, state: State) ?u16 {
        const self: *BoundRun = @ptrCast(@alignCast(ctx));
        _ = c.lua_rawgeti(state, c.LUA_REGISTRYINDEX, self.function);
        pushBase(state, self.host, self.host.metadataOf(self.arena, self.agent_id) catch outOfMemory(state), 0);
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

    fn finish(ctx: *anyopaque, state: State, results: c_int) void {
        const self: *BoundRun = @ptrCast(@alignCast(ctx));
        if (results < 1 or c.lua_isnoneornil(state, -results)) return;
        switch (self.mode) {
            .execute => {
                self.result_json = lua.read(state, lua.Json, self.arena, -results, .{ .setting = "execute()" }).text;
            },
            .options => {
                const result = readOptionsResult(state, self.arena, c.lua_absindex(state, -results));
                self.result_json = std.json.Stringify.valueAlloc(self.arena, result, .{}) catch outOfMemory(state);
            },
        }
    }
};

const ParamOption = struct {
    option: actions.ParamOption,

    pub fn fromLua(reader: *lua.Reader, path: *const lua.Path, index: c_int) ParamOption {
        const Fields = struct { label: lua.NonEmpty, detail: lua.Text = .{}, value: ?lua.Json = null };
        const fields: Fields = switch (c.lua_type(reader.state, index)) {
            c.LUA_TSTRING => .{ .label = reader.value(lua.NonEmpty, path, index) },
            c.LUA_TTABLE => reader.value(Fields, path, index),
            else => reader.mustBe(path, "a string or a table"),
        };
        return .{ .option = .{
            .label = fields.label.text,
            .detail = fields.detail.text,
            .value = .{ .text = if (fields.value) |given| given.text else "" },
        } };
    }

    fn all(state: State, arena: Allocator, given: []const ParamOption) []const actions.ParamOption {
        const options = arena.alloc(actions.ParamOption, given.len) catch outOfMemory(state);
        for (options, given) |*option, item| option.* = item.option;
        return options;
    }
};

/// Positions in a list of options, which Lua counts from 1.
const Selected = struct {
    positions: lua.OneOrMany(u32) = .{},

    pub fn fromLua(reader: *lua.Reader, path: *const lua.Path, index: c_int) Selected {
        return .{ .positions = reader.value(lua.OneOrMany(u32), path, index) };
    }

    fn problem(self: Selected, options: usize) ?[]const u8 {
        for (self.positions.items) |position| {
            if (position < 1 or position > options) return "selected is out of range";
        }
        return null;
    }

    fn indices(self: Selected, state: State, arena: Allocator) []const u32 {
        const list = arena.alloc(u32, self.positions.items.len) catch outOfMemory(state);
        for (list, self.positions.items) |*index, position| index.* = position - 1;
        return list;
    }
};

/// Reads the value that an `options` function returned at `index`.
fn readOptionsResult(state: State, arena: Allocator, index: c_int) actions.OptionsResult {
    const Fields = struct {
        options: []const ParamOption = &.{},
        selected: Selected = .{},
        value: lua.Text = .{},
        placeholder: lua.Text = .{},

        const Self = @This();

        pub fn check(self: Self) ?[]const u8 {
            return self.selected.problem(self.options.len);
        }
    };
    const path: lua.Path = .{ .setting = "options()" };
    const listed = c.lua_type(state, index) == c.LUA_TTABLE and c.lua_rawlen(state, index) > 0;
    const fields: Fields = if (listed)
        .{ .options = lua.read(state, []const ParamOption, arena, index, path) }
    else
        lua.read(state, Fields, arena, index, path);
    return .{
        .options = ParamOption.all(state, arena, fields.options),
        .selected = fields.selected.indices(state, arena),
        .value = fields.value.text,
        .placeholder = fields.placeholder.text,
    };
}

const ActionFields = struct {
    name: Name,
    label: lua.Text = .{},
    description: lua.Text = .{},
    hidden: bool = false,
    ui: ?lua.OneOrMany(lua.NonEmpty) = null,
    params: []const Param = &.{},
    execute: lua.Function,

    const Name = struct {
        text: []const u8,

        pub fn fromLua(reader: *lua.Reader, path: *const lua.Path, index: c_int) Name {
            const text = reader.value([]const u8, path, index);
            const dot = std.mem.findScalar(u8, text, '.') orelse
                reader.fail("jig.action: name must be namespace.name, got '{s}'", .{text});
            validateNamespace(reader.state, text[0..dot], "jig.action");
            validateEventName(reader.state, text[dot + 1 ..], "jig.action");
            return .{ .text = text };
        }
    };

    const Param = struct {
        name: lua.NonEmpty,
        label: lua.Text = .{},
        description: lua.Text = .{},
        required: bool = true,
        prompt: ?bool = null,
        placeholder: lua.Text = .{},
        value: lua.Text = .{},
        options: ?ParamOptions = null,
        selected: Selected = .{},
        multiple: bool = false,
        custom: bool = false,
        skipsingle: bool = false,

        pub fn check(self: Param) ?[]const u8 {
            return switch (self.options orelse return null) {
                .list => |list| self.selected.problem(list.len),
                .function => null,
            };
        }
    };

    const ParamOptions = union(enum) {
        list: []const ParamOption,
        function: lua.Function,

        pub fn fromLua(reader: *lua.Reader, path: *const lua.Path, index: c_int) ParamOptions {
            return switch (c.lua_type(reader.state, index)) {
                c.LUA_TFUNCTION => .{ .function = reader.value(lua.Function, path, index) },
                c.LUA_TTABLE => .{ .list = reader.value([]const ParamOption, path, index) },
                else => reader.mustBe(path, "a list or a function"),
            };
        }
    };

    pub fn check(self: ActionFields) ?[]const u8 {
        if (!self.hidden and self.label.text.len == 0) return "label is required";
        if (self.ui) |ui| if (ui.items.len == 0) return "ui must not be empty";
        for (self.params, 0..) |param, count| {
            for (self.params[0..count]) |earlier| {
                if (std.mem.eql(u8, earlier.name.text, param.name.text)) return "two params have the same name";
            }
        }
        return null;
    }

    fn customParams(self: ActionFields, state: State, arena: Allocator) []const Host.CustomActionParam {
        const params = arena.alloc(Host.CustomActionParam, self.params.len) catch outOfMemory(state);
        for (params, self.params) |*param, fields| {
            const list: []const ParamOption, const function: ?c_int = if (fields.options) |options| switch (options) {
                .list => |list| .{ list, null },
                .function => |function| .{ &.{}, function.ref },
            } else .{ &.{}, null };
            const fixed = fields.options != null and function == null;
            param.* = .{
                .param = .{
                    .name = fields.name.text,
                    .label = fields.label.text,
                    .description = fields.description.text,
                    .kind = if (fields.options == null) .text else .choice,
                    .required = fields.required,
                    .prompt = fields.prompt orelse fields.required,
                    .placeholder = fields.placeholder.text,
                    .value = fields.value.text,
                    .options = ParamOption.all(state, arena, list),
                    .selected = if (fixed) fields.selected.indices(state, arena) else &.{},
                    .multiple = fields.multiple,
                    .custom = fields.custom,
                    .skip_single = fields.skipsingle,
                    .dynamic = function != null,
                },
                .options_ref = function,
            };
        }
        return params;
    }
};

fn registerAction(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null orelse return 0;
    const host = Host.of(state);
    const arena = host.jobArena();
    const fields = lua.read(state, ActionFields, arena, 1, .{ .call = "jig.action" });
    storeCustomAction(host, .{
        .name = fields.name.text,
        .label = fields.label.text,
        .description = fields.description.text,
        .ui = textsOf(state, arena, if (fields.ui) |ui| ui.items else &.{}),
        .hidden = fields.hidden,
        .params = fields.customParams(state, arena),
        .function = fields.execute.ref,
    }) catch {
        c.luaL_unref(state, c.LUA_REGISTRYINDEX, fields.execute.ref);
        outOfMemory(state);
    };
    const changed = host.custom_actions.load(host.io).changed;
    if (changed) |cb| cb.notify(cb.ctx);
    return 0;
}

/// The `text` of each item.
fn textsOf(state: State, arena: Allocator, items: anytype) []const []const u8 {
    const texts = arena.alloc([]const u8, items.len) catch outOfMemory(state);
    for (texts, items) |*text, item| text.* = item.text;
    return texts;
}

fn storeCustomAction(host: *Host, given: Host.CustomAction) Allocator.Error!void {
    const action = try owned.dupe(host.gpa, given);
    errdefer owned.deinit(host.gpa, action);

    const guard = host.custom_actions.lock(host.io);
    defer guard.unlock(host.io);
    const entries = &guard.value.entries;
    for (entries.items) |*existing| {
        if (!std.mem.eql(u8, existing.name, action.name)) continue;
        owned.deinit(host.gpa, existing.*);
        existing.* = action;
        return;
    }
    try entries.append(host.gpa, action);
}

fn pushHint(state: State, hint: ui_status.Hint) void {
    lua.push(state, .{
        .name = hint.name,
        .label = hint.label,
        .description = if (hint.description.len > 0) hint.description else null,
    });
}

/// Pushes `ctx.actions`: each action that `agent` can run now, at its
/// name, with `trigger`.
fn pushActions(state: State, host: *Host, agent: []const u8) void {
    const arena = host.jobArena();
    const hints = if (host.core.list_actions) |list|
        list(host.core.ctx, arena, agent) catch outOfMemory(state)
    else
        &.{};
    pushActionTree(state, host, agent, "", hints);
}

/// Pushes `ctx.calls`: each running call of `agent` with its `id`, `name`
/// and `actions`.
fn pushCalls(state: State, host: *Host, agent: []const u8) void {
    const arena = host.jobArena();
    const calls = if (host.core.list_calls) |list|
        list(host.core.ctx, arena, agent) catch outOfMemory(state)
    else
        &.{};
    c.lua_createtable(state, @intCast(calls.len), 0);
    for (calls, 1..) |call, index| {
        c.lua_createtable(state, 0, 3);
        lua.pushString(state, call.id);
        c.lua_setfield(state, -2, "id");
        lua.pushString(state, protocol.dottedToolName(arena, call.name) catch outOfMemory(state));
        c.lua_setfield(state, -2, "name");
        pushActionTree(state, host, agent, call.id, call.actions);
        c.lua_setfield(state, -2, "actions");
        c.lua_rawseti(state, -2, @intCast(index));
    }
}

/// Pushes a table with each action of `hints` at its name. `trigger` runs
/// an action of `agent`, or of its running call `call_id` when it is not
/// empty.
fn pushActionTree(
    state: State,
    host: *Host,
    agent: []const u8,
    call_id: []const u8,
    hints: []const ui_status.Hint,
) void {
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
        lua.pushString(state, agent);
        lua.pushString(state, call_id);
        c.lua_pushcclosure(state, triggerAction, 4);
        c.lua_setfield(state, -2, "trigger");
        c.lua_rawset(state, -3);
        c.lua_settop(state, top);
    }
}

fn triggerAction(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    const host = Host.of(state);
    const name = lua.string(state, c.lua_upvalueindex(2)).?;
    const agent = lua.string(state, c.lua_upvalueindex(3)).?;
    const call_id = lua.string(state, c.lua_upvalueindex(4)).?;
    const ran = if (call_id.len == 0)
        if (host.core.trigger_action) |trigger| trigger(host.core.ctx, agent, name) else false
    else if (host.core.trigger_call) |trigger| trigger(host.core.ctx, agent, call_id, name) else false;
    c.lua_pushboolean(state, @intFromBool(ran));
    return 1;
}

fn uiAction(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    const host = Host.of(state);
    const arena = host.jobArena();
    if (c.lua_type(state, 1) != c.LUA_TSTRING) {
        lua.raise(state, "jig.ui.action: name must be a string", .{});
    }
    const full = lua.string(state, 1).?;
    const dot = std.mem.findScalar(u8, full, '.') orelse
        lua.raise(state, "jig.ui.action: name must be '<ui>.<action>'", .{});
    const ui_name = full[0..dot];
    const action_name = full[dot + 1 ..];
    if (ui_name.len == 0 or action_name.len == 0) {
        lua.raise(state, "jig.ui.action: name must be '<ui>.<action>'", .{});
    }
    var parts = std.mem.splitScalar(u8, action_name, '.');
    while (parts.next()) |part| {
        if (part.len == 0) lua.raise(state, "jig.ui.action: name must be '<ui>.<action>'", .{});
    }
    const args_json: []const u8 = switch (c.lua_type(state, 2)) {
        c.LUA_TNONE, c.LUA_TNIL => "",
        c.LUA_TTABLE => encode(state, arena, 2, "jig.ui.action"),
        else => lua.raise(state, "jig.ui.action: args must be a table or nil", .{}),
    };
    const work = host.job();
    const Fields = struct { ui: ?u32 = null, execute: ?lua.Callable = null };
    c.lua_settop(state, 3);
    const options = lua.read(state, ?Fields, arena, 3, .{ .call = "jig.ui.action" }) orelse Fields{};
    const target = options.ui orelse if (work) |active| active.peer else null;
    if (options.execute == null) c.lua_pushnil(state) else _ = c.lua_getfield(state, 3, "execute");
    const execute = c.lua_gettop(state);

    const call = if (host.core.run_ui_action) |run|
        run(host.core.ctx, target, ui_name, action_name, args_json, host.uiResultHandler())
    else
        null;
    const started = call orelse {
        c.lua_pushnil(state);
        lua.pushString(state, arena.print("no attached UI declares the action {s}", .{full}) catch outOfMemory(state));
        return 2;
    };

    const running = if (work) |active| active.running else null;
    const asker = if (running) |active_call|
        active_call.ctx.env.metadata.agent_id orelse ""
    else if (work) |active|
        active.agent orelse ""
    else
        "";

    c.lua_createtable(state, 0, 1);
    c.lua_pushinteger(state, started.id);
    c.lua_setfield(state, -2, "id");
    _ = c.luaL_getmetatable(state, ui_call_meta);
    _ = c.lua_setmetatable(state, -2);
    const handle = c.lua_gettop(state);

    c.lua_createtable(state, 0, 8);
    c.lua_pushinteger(state, started.targets);
    c.lua_setfield(state, -2, "n");
    c.lua_pushinteger(state, 0);
    c.lua_setfield(state, -2, "got");
    c.lua_pushinteger(state, 1);
    c.lua_setfield(state, -2, "next");
    c.lua_createtable(state, @intCast(started.targets), 0);
    c.lua_setfield(state, -2, "results");
    const event: *Io.Event = @ptrCast(@alignCast(c.lua_newuserdatauv(state, @sizeOf(Io.Event), 0).?));
    event.* = .unset;
    c.lua_setfield(state, -2, "event");
    if (asker.len > 0) setString(state, "agent", asker);
    c.lua_pushvalue(state, execute);
    c.lua_setfield(state, -2, "fn");
    c.lua_rawsetp(state, handle, &ui_call_state);

    _ = c.lua_rawgeti(state, c.LUA_REGISTRYINDEX, host.open_calls);
    c.lua_pushvalue(state, handle);
    c.lua_rawseti(state, -2, started.id);
    c.lua_settop(state, handle);
    return 1;
}

/// Pushes the private state of the call handle at `index`.
fn pushCallState(state: State, index: c_int) void {
    if (c.lua_type(state, index) != c.LUA_TTABLE or c.lua_rawgetp(state, index, &ui_call_state) != c.LUA_TTABLE) {
        lua.raise(state, "the handle of a UI action call is needed, as in call:results()", .{});
    }
}

fn callInt(state: State, index: c_int, name: [:0]const u8) c.lua_Integer {
    _ = c.lua_getfield(state, index, name);
    defer c.lua_settop(state, -2);
    return c.lua_tointegerx(state, -1, null);
}

fn callFlag(state: State, index: c_int, name: [:0]const u8) bool {
    _ = c.lua_getfield(state, index, name);
    defer c.lua_settop(state, -2);
    return c.lua_toboolean(state, -1) != 0;
}

/// Returns the generic `for` values that iterate the results of a call in
/// the order they arrive. Leaving the loop early cancels the call.
fn callResults(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    pushCallState(state, 1);
    if (callFlag(state, -1, "waiting")) {
        lua.raise(state, "call:results: already waiting on this call", .{});
    }
    c.lua_settop(state, 1);
    c.lua_pushlightuserdata(state, Host.of(state));
    c.lua_pushcclosure(state, callNext, 1);
    c.lua_pushvalue(state, 1);
    c.lua_pushnil(state);
    c.lua_pushvalue(state, 1);
    return 4;
}

/// Pushes the next buffered result of the call whose state is at `call`.
/// Returns false when there is none.
fn pushNextResult(state: State, call: c_int) bool {
    const next = callInt(state, call, "next");
    _ = c.lua_getfield(state, call, "results");
    if (c.lua_rawgeti(state, -1, next) == c.LUA_TNIL) {
        c.lua_settop(state, -3);
        return false;
    }
    dropSecond(state);
    c.lua_pushinteger(state, next + 1);
    c.lua_setfield(state, call, "next");
    return true;
}

fn callNext(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    const host = Host.of(state);
    pushCallState(state, 1);
    c.lua_replace(state, 2);
    c.lua_settop(state, 2);
    if (pushNextResult(state, 2)) return 1;
    if (callFlag(state, 2, "done")) return 0;
    if (callFlag(state, 2, "waiting")) {
        lua.raise(state, "call:results: already waiting on this call", .{});
    }
    if (!host.lua_actor.canWait(state)) {
        lua.raise(state, "call:results: cannot wait here", .{});
    }
    _ = c.lua_getfield(state, 2, "event");
    const event: *Io.Event = @ptrCast(@alignCast(c.lua_touserdata(state, -1).?));
    c.lua_settop(state, 2);
    const id: u32 = @intCast(callInt(state, 1, "id"));
    event.reset();
    c.lua_pushboolean(state, 1);
    c.lua_setfield(state, 2, "waiting");
    const run = host.jobArena().create(ResultWait) catch outOfMemory(state);
    run.* = .{
        .host = host,
        .call_id = id,
        .event = event,
        .request = host.lua_actor.running orelse unreachable,
        .wait = .{ .ctx = run, .run = ResultWait.run, .cancel_queued = ResultWait.cancelQueued },
    };
    return host.lua_actor.wait(state, &run.wait, waitedResult, 0);
}

fn waitedResult(state_or_null: ?State, _: c_int, _: c.lua_KContext) callconv(.c) c_int {
    const state = state_or_null.?;
    c.lua_pushnil(state);
    c.lua_setfield(state, 2, "waiting");
    Host.of(state).vm.raiseIfStopped(state);
    if (pushNextResult(state, 2)) return 1;
    return 0;
}

const ResultWait = struct {
    host: *Host,
    call_id: u32,
    event: *Io.Event,
    request: *LuaActor.Request,
    wait: LuaActor.Wait,

    fn run(ctx: *anyopaque, io: Io) void {
        const self: *ResultWait = @ptrCast(@alignCast(ctx));
        var listener: Latch.Listener = .{ .event = self.event };
        self.request.cancel.listen(io, &listener);
        defer self.request.cancel.unlisten(io, &listener);
        if (self.request.abort) |abort| {
            var stopped: Latch.Listener = .{ .event = self.event };
            abort.listen(io, &stopped);
            defer abort.unlisten(io, &stopped);
            self.event.waitUncancelable(io);
        } else {
            self.event.waitUncancelable(io);
        }
    }

    fn cancelQueued(ctx: *anyopaque) void {
        const self: *ResultWait = @ptrCast(@alignCast(ctx));
        const main = self.host.vm.main;
        if (c.lua_checkstack(main, 4) == 0) return;
        const top = c.lua_gettop(main);
        defer c.lua_settop(main, top);
        _ = c.lua_rawgeti(main, c.LUA_REGISTRYINDEX, self.host.open_calls);
        if (c.lua_rawgeti(main, -1, self.call_id) == c.LUA_TTABLE) {
            if (c.lua_rawgetp(main, -1, &ui_call_state) == c.LUA_TTABLE) {
                c.lua_pushnil(main);
                c.lua_setfield(main, -2, "waiting");
            }
        }
    }
};

/// Cancels the call unless all its results arrived.
fn callCancel(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    const host = Host.of(state);
    pushCallState(state, 1);
    const call = c.lua_gettop(state);
    if (callFlag(state, call, "done")) return 0;
    c.lua_pushboolean(state, 1);
    c.lua_setfield(state, call, "done");
    const id = callInt(state, 1, "id");
    _ = c.lua_rawgeti(state, c.LUA_REGISTRYINDEX, host.open_calls);
    c.lua_pushnil(state);
    c.lua_rawseti(state, -2, id);
    c.lua_settop(state, call);
    if (callFlag(state, call, "waiting")) {
        _ = c.lua_getfield(state, call, "event");
        const event: *Io.Event = @ptrCast(@alignCast(c.lua_touserdata(state, -1).?));
        event.set(host.io);
        c.lua_settop(state, call);
    }
    if (host.core.cancel_ui_action) |cancel| cancel(host.core.ctx, @intCast(id));
    return 0;
}

const UiResultRun = struct {
    host: *Host,
    result: Core.UiResult,

    fn start(ctx: *anyopaque, state: State) ?u16 {
        const self: *UiResultRun = @ptrCast(@alignCast(ctx));
        const host = self.host;
        const result = self.result;
        _ = c.lua_rawgeti(state, c.LUA_REGISTRYINDEX, host.open_calls);
        const open = c.lua_gettop(state);
        if (c.lua_rawgeti(state, open, result.call) != c.LUA_TTABLE) return null;
        pushCallState(state, -1);
        const call = c.lua_gettop(state);

        c.lua_createtable(state, 0, 3);
        c.lua_pushinteger(state, result.ui);
        c.lua_setfield(state, -2, "ui");
        setString(state, "name", result.name);
        switch (result.outcome) {
            .result => |text| if (text.len > 0) {
                lua.pushJsonText(state, host.jobArena(), text);
                c.lua_setfield(state, -2, "result");
            },
            .err => |message| setString(state, "error", message),
        }
        const pushed = c.lua_gettop(state);

        const got = callInt(state, call, "got") + 1;
        c.lua_pushinteger(state, got);
        c.lua_setfield(state, call, "got");
        _ = c.lua_getfield(state, call, "results");
        c.lua_pushvalue(state, pushed);
        c.lua_rawseti(state, -2, got);
        c.lua_settop(state, pushed);
        if (got >= callInt(state, call, "n")) {
            c.lua_pushboolean(state, 1);
            c.lua_setfield(state, call, "done");
            c.lua_pushnil(state);
            c.lua_rawseti(state, open, result.call);
        }
        if (callFlag(state, call, "waiting")) {
            _ = c.lua_getfield(state, call, "event");
            const event: *Io.Event = @ptrCast(@alignCast(c.lua_touserdata(state, -1).?));
            event.set(host.io);
            c.lua_settop(state, pushed);
        }
        if (c.lua_getfield(state, call, "fn") != c.LUA_TFUNCTION) return null;
        const asker = if (c.lua_getfield(state, call, "agent") == c.LUA_TSTRING) lua.string(state, -1).? else "";
        const meta = host.metadataOf(host.jobArena(), asker) catch outOfMemory(state);
        c.lua_settop(state, -2);
        pushBase(state, host, meta, 0);
        c.lua_pushvalue(state, pushed);
        return 2;
    }

    fn finish(_: *anyopaque, _: State, _: c_int) void {}
};

fn uiList(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    const host = Host.of(state);
    const list = if (host.core.list_uis) |list_uis|
        list_uis(host.core.ctx, host.jobArena()) catch outOfMemory(state)
    else
        &.{};
    c.lua_createtable(state, @intCast(list.len), 0);
    for (list, 1..) |ui, number| {
        c.lua_createtable(state, 0, 4);
        c.lua_pushinteger(state, ui.serial);
        c.lua_setfield(state, -2, "id");
        setString(state, "name", ui.name);
        setStrings(state, "actions", ui.actions);
        setStrings(state, "accept", ui.accept);
        c.lua_rawseti(state, -2, @intCast(number));
    }
    return 1;
}

fn dialogClose(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    const host = Host.of(state);
    const id = lua_ui.handleId(state, 1);
    _ = c.lua_rawgeti(state, c.LUA_REGISTRYINDEX, host.open_dialogs);
    if (c.lua_rawgeti(state, -1, id) != c.LUA_TTABLE) return 0;
    if (host.core.close_dialog) |close| close(host.core.ctx, id);
    const delivering = if (host.job()) |work| work.delivering else null;
    if (delivering != id) {
        host.finishDialog(state, id, null, false);
    }
    return 0;
}

fn dialogWait(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    const host = Host.of(state);
    const id = lua_ui.handleId(state, 1);
    c.lua_settop(state, 1);
    _ = c.lua_rawgeti(state, c.LUA_REGISTRYINDEX, host.open_dialogs);
    if (c.lua_rawgeti(state, 2, id) != c.LUA_TTABLE) {
        c.lua_pushnil(state);
        return 1;
    }
    if (!host.lua_actor.canWait(state)) {
        lua.raise(state, "dialog:wait: cannot wait here", .{});
    }
    const current = host.lua_actor.running orelse unreachable;
    if (current.isCanceledTask()) {
        host.vm.raiseIfStopped(state);
        lua.raise(state, "canceled", .{});
    }
    const run = host.jobArena().create(DialogWait) catch outOfMemory(state);
    run.* = .{
        .host = host,
        .id = id,
        .request = current,
        .wait = .{ .ctx = run, .run = DialogWait.run, .cancel_queued = DialogWait.cancelQueued },
    };
    if (host.registerWait(state, id, "dialog:wait", &run.answered)) |reason| {
        lua.raise(state, "dialog:wait: {s}", .{reason});
    }
    return host.lua_actor.wait(state, &run.wait, waitedDialog, @intCast(@intFromPtr(run)));
}

fn waitedDialog(state_or_null: ?State, _: c_int, _: c.lua_KContext) callconv(.c) c_int {
    const state = state_or_null.?;
    Host.of(state).vm.raiseIfStopped(state);
    _ = c.lua_getfield(state, 3, "answer");
    return 1;
}

const DialogWait = struct {
    host: *Host,
    id: u32,
    request: *LuaActor.Request,
    answered: Io.Event = .unset,
    wait: LuaActor.Wait,

    fn run(ctx: *anyopaque, _: Io) void {
        const self: *DialogWait = @ptrCast(@alignCast(ctx));
        const io = self.host.io;
        var listener: Latch.Listener = .{ .event = &self.answered };
        self.request.cancel.listen(io, &listener);
        defer self.request.cancel.unlisten(io, &listener);
        _ = self.host.awaitDialog(self.request.arena, self.id, &self.answered, self.request.abort);
    }

    fn cancelQueued(ctx: *anyopaque) void {
        const self: *DialogWait = @ptrCast(@alignCast(ctx));
        {
            const guard = self.host.waits.lock(self.host.io);
            defer guard.unlock(self.host.io);
            if (guard.value.fetchRemove(self.id)) |entry| {
                if (entry.value.reason) |reason| self.host.gpa.free(reason);
            }
        }
        self.host.closeDialogOnActor(self.host.vm.main, self.id);
    }
};

/// Removes the value under the top of the stack.
fn dropSecond(state: State) void {
    c.lua_rotate(state, -2, 1);
    c.lua_settop(state, -2);
}

const DeliverRun = struct {
    host: *Host,
    reply: dialogs.Reply,
    found: bool = false,
    has_fn: bool = false,

    fn start(ctx: *anyopaque, state: State) ?u16 {
        const self: *DeliverRun = @ptrCast(@alignCast(ctx));
        _ = c.lua_rawgeti(state, c.LUA_REGISTRYINDEX, self.host.open_dialogs);
        if (c.lua_rawgeti(state, -1, self.reply.id) != c.LUA_TTABLE) return null;
        const entry = c.lua_gettop(state);
        self.found = true;
        lua_ui.pushDialogAnswer(state, entry, self.reply.answer);
        c.lua_setfield(state, entry, "answer");
        if (c.lua_getfield(state, entry, "fn") != c.LUA_TFUNCTION) {
            c.lua_settop(state, entry);
            return null;
        }
        self.has_fn = true;
        _ = c.lua_getfield(state, entry, "blocks_agent");
        if (self.host.job()) |work| work.blocks_agent = c.lua_toboolean(state, -1) != 0;
        c.lua_settop(state, -2);
        const asker = if (c.lua_getfield(state, entry, "agent") == c.LUA_TSTRING) lua.string(state, -1).? else "";
        const arena = self.host.jobArena();
        const meta = self.host.metadataOf(arena, asker) catch outOfMemory(state);
        c.lua_settop(state, -2);
        pushBase(state, self.host, meta, 0);
        _ = c.lua_getfield(state, entry, "answer");
        return 2;
    }

    fn finish(ctx: *anyopaque, state: State, results: c_int) void {
        const self: *DeliverRun = @ptrCast(@alignCast(ctx));
        if (!self.found) return;
        const reason: ?[]const u8 = if (self.has_fn) blk: {
            keepFirst(state, results);
            break :blk if (c.lua_type(state, -1) == c.LUA_TSTRING) lua.string(state, -1).? else null;
        } else null;
        self.host.finishDialog(state, self.reply.id, reason, self.reply.answer != .cancel);
    }
};

fn uiSurfacesSet(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    const host = Host.of(state);
    const arena = host.jobArena();
    const id = lua_ui.checkSurfaceId(state, 1, "jig.ui.surfaces.set");
    const spec = lua_ui.readSurfaceSpec(state, arena);
    const set = host.core.surfaces_set orelse lua.raise(state, "jig.ui.surfaces.set: unavailable", .{});
    set(host.core.ctx, id, spec) catch |err| switch (err) {
        error.OutOfMemory => outOfMemory(state),
        else => lua.raise(state, "jig.ui.surfaces.set: {s}", .{@errorName(err)}),
    };
    return 0;
}

fn uiSurfacesGet(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    const host = Host.of(state);
    if (c.lua_type(state, 1) != c.LUA_TSTRING) {
        lua.raise(state, "jig.ui.surfaces.get: id must be a string", .{});
    }
    const id = lua.string(state, 1).?;
    const get = host.core.surfaces_get orelse {
        c.lua_pushnil(state);
        return 1;
    };
    const arena = host.jobArena();
    const surf = (get(host.core.ctx, arena, id) catch outOfMemory(state)) orelse {
        c.lua_pushnil(state);
        return 1;
    };
    lua_ui.pushSurface(state, arena, surf);
    return 1;
}

fn uiSurfacesList(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    const host = Host.of(state);
    const list_fn = host.core.surfaces_list orelse {
        c.lua_createtable(state, 0, 0);
        return 1;
    };
    const arena = host.jobArena();
    const items = list_fn(host.core.ctx, arena) catch outOfMemory(state);
    lua_ui.pushSurfaceList(state, arena, items);
    return 1;
}

fn uiDialog(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    const host = Host.of(state);
    const arena = host.jobArena();
    const spec = lua_ui.readDialogSpec(state, arena);

    const work = host.job();
    const running = if (work) |active| active.running else null;
    const asker = if (running) |call|
        call.ctx.env.metadata.agent_id orelse ""
    else if (work) |active|
        active.agent orelse ""
    else
        "";
    const blocks_agent = if (work) |active| active.blocks_agent else true;
    const dialog: dialogs.Dialog = .{
        .id = 0,
        .agent = if (blocks_agent) asker else "",
        .activity = spec.activity,
        .questions = spec.questions,
    };
    const id: u32 = if (host.core.open_dialog) |open|
        open(host.core.ctx, dialog, host.dialogHandler()) catch outOfMemory(state)
    else
        0;

    c.lua_createtable(state, 0, 1);
    c.lua_pushinteger(state, id);
    c.lua_setfield(state, -2, "id");
    _ = c.luaL_getmetatable(state, dialog_meta);
    _ = c.lua_setmetatable(state, -2);
    const handle = c.lua_gettop(state);

    if (id == 0) {
        if (spec.has_fn) {
            c.lua_pushvalue(state, 2);
            const meta: tools.Context.Metadata = if (running) |call|
                call.ctx.env.metadata
            else
                host.metadataOf(arena, asker) catch outOfMemory(state);
            pushBase(state, host, meta, 0);
            c.lua_pushnil(state);
            c.lua_callk(state, 2, 0, 0, null);
        }
        c.lua_settop(state, handle);
        return 1;
    }

    _ = c.lua_rawgeti(state, c.LUA_REGISTRYINDEX, host.open_dialogs);
    c.lua_createtable(state, 0, 5);
    c.lua_pushvalue(state, 3);
    c.lua_setfield(state, -2, "items");
    if (asker.len > 0) setString(state, "agent", asker);
    c.lua_pushboolean(state, @intFromBool(blocks_agent));
    c.lua_setfield(state, -2, "blocks_agent");
    if (spec.has_fn) {
        c.lua_pushvalue(state, 2);
        c.lua_setfield(state, -2, "fn");
    }
    c.lua_rawseti(state, -2, id);
    c.lua_settop(state, handle);
    return 1;
}

const HookEvent = enum(c_int) {
    step_start,
    step_end,
    tool_call,
    tool_result,
    turn_start,
    before_turn_end,
    turn_end,
    ui_attach,
    change_directory,
    surface_view,
    agent_spawn,
    agent_quiescent,

    const names: [std.enums.values(HookEvent).len:null][*c]const u8 = blk: {
        const values = std.enums.values(HookEvent);
        var list: [values.len:null][*c]const u8 = undefined;
        for (values, 0..) |value, i| list[i] = @tagName(value).ptr;
        break :blk list;
    };
};

var custom_events_key: u8 = 0;

/// Maximum Lua call-stack depth allowed when entering `emit`.
const max_emit_stack_depth = 64;

const LuaHook = struct {
    host: *Host,
    name: []const u8,
    function: c_int,
};

const isValidEventSegment = library.isValidEventSegment;
const validateNamespace = library.validateNamespace;
const validateEventName = library.validateEventName;

fn hookLocation(state: State, arena: Allocator) []const u8 {
    c.luaL_where(state, 1);
    const place = std.mem.trimEnd(u8, lua.string(state, -1) orelse "", ": ");
    const name = arena.dupe(u8, if (place.len > 0) place else "lua") catch outOfMemory(state);
    c.lua_settop(state, -2);
    return name;
}

fn on(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    const host = Host.of(state);
    const builder = host.builder orelse lua.raise(state, "jig.on: only available during init", .{});
    const arena = host.kept.allocator();
    var len: usize = 0;
    const raw = c.luaL_checklstring(state, 1, &len);
    const event_name = raw[0..len];
    c.luaL_checktype(state, 2, c.LUA_TFUNCTION);

    if (std.mem.findScalar(u8, event_name, '.')) |dot| {
        const namespace = event_name[0..dot];
        const rest = event_name[dot + 1 ..];
        validateNamespace(state, namespace, "event");
        validateEventName(state, rest, "event");

        const place = hookLocation(state, arena);
        _ = c.lua_rawgetp(state, c.LUA_REGISTRYINDEX, &custom_events_key);
        c.lua_pushvalue(state, 1);
        if (c.lua_rawget(state, 3) != c.LUA_TTABLE) {
            c.lua_settop(state, 3);
            c.lua_createtable(state, 1, 0);
            c.lua_pushvalue(state, 1);
            c.lua_pushvalue(state, -2);
            c.lua_rawset(state, 3);
        }
        c.lua_createtable(state, 2, 0);
        lua.pushString(state, place);
        c.lua_rawseti(state, -2, 1);
        c.lua_pushvalue(state, 2);
        c.lua_rawseti(state, -2, 2);
        const next_idx: c.lua_Integer = @intCast(c.lua_rawlen(state, 4) + 1);
        c.lua_rawseti(state, 4, next_idx);
        return 0;
    }

    const event: HookEvent = @fromBackingInt(@intCast(c.luaL_checkoption(state, 1, null, &HookEvent.names)));

    const name = hookLocation(state, arena);
    c.lua_settop(state, 2);

    const kept = arena.create(LuaHook) catch outOfMemory(state);
    kept.* = .{ .host = host, .name = name, .function = c.luaL_ref(state, c.LUA_REGISTRYINDEX) };
    var hook: registry.Hook = .{ .name = name, .ctx = kept };
    switch (event) {
        .step_start => hook.step_start = stepStart,
        .step_end => hook.step_end = stepEnd,
        .tool_call => hook.tool_call = checkCall,
        .tool_result => hook.tool_result = changeResult,
        .turn_start => hook.turn_start = turnStart,
        .before_turn_end => hook.before_turn_end = beforeTurnEnd,
        .turn_end => hook.turn_end = turnEnd,
        .ui_attach => hook.ui_attach = attachUi,
        .change_directory => hook.change_directory = changedDirectory,
        .surface_view => hook.surface_view = surfaceViewed,
        .agent_spawn => hook.agent_spawn = turnStart,
        .agent_quiescent => hook.agent_quiescent = agentQuiescent,
    }
    builder.hook(hook) catch outOfMemory(state);
    return 0;
}

const ConverterFields = struct {
    from: From,
    to: Mime,
    convert: lua.Function,

    const From = struct {
        mime: []const Pattern = &.{},
        lang: []const Language = &.{},

        pub fn fromLua(reader: *lua.Reader, path: *const lua.Path, index: c_int) From {
            const Fields = struct {
                mime: ?lua.OneOrMany(Pattern) = null,
                lang: ?lua.OneOrMany(Language) = null,

                const Self = @This();

                pub fn check(self: Self) ?[]const u8 {
                    if (self.mime == null and self.lang == null) return "mime or lang is required";
                    if (self.mime) |mime| if (mime.items.len == 0) return "mime must not be empty";
                    if (self.lang) |lang| if (lang.items.len == 0) return "lang must not be empty";
                    return null;
                }
            };
            const state = reader.state;
            const kind = c.lua_type(state, index);
            if (kind != c.LUA_TSTRING and kind != c.LUA_TTABLE) reader.mustBe(path, "a string or a table");
            if (kind == c.LUA_TSTRING or c.lua_rawlen(state, index) > 0) {
                return .{ .mime = reader.value(lua.OneOrMany(Pattern), path, index).items };
            }
            const fields = reader.value(Fields, path, index);
            return .{
                .mime = if (fields.mime) |mime| mime.items else &.{},
                .lang = if (fields.lang) |lang| lang.items else &.{},
            };
        }
    };

    const Mime = struct {
        text: []const u8,

        pub fn fromLua(reader: *lua.Reader, path: *const lua.Path, index: c_int) Mime {
            const text = reader.value([]const u8, path, index);
            if (!tools.display.isValidMime(text)) reader.mustBe(path, "a valid concrete MIME type");
            return .{ .text = text };
        }
    };

    const Pattern = struct {
        text: []const u8,

        pub fn fromLua(reader: *lua.Reader, path: *const lua.Path, index: c_int) Pattern {
            const text = reader.value([]const u8, path, index);
            if (tools.display.isValidMimePattern(text)) return .{ .text = text };
            reader.fail("{f}: invalid MIME type or pattern '{s}'", .{ path.*, text });
        }
    };

    const Language = struct {
        text: []const u8,

        pub fn fromLua(reader: *lua.Reader, path: *const lua.Path, index: c_int) Language {
            const text = reader.value([]const u8, path, index);
            if (text.len == 0 or std.mem.findAny(u8, text, "/" ++ std.ascii.whitespace) != null) {
                reader.fail("{f}: invalid language '{s}'", .{ path.*, text });
            }
            return .{ .text = std.ascii.allocLowerString(reader.arena, text) catch outOfMemory(reader.state) };
        }
    };
};

fn registerConverter(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    const host = Host.of(state);
    const builder = host.builder orelse lua.raise(state, "jig.converter: only available during init", .{});
    const arena = host.kept.allocator();
    const fields = lua.read(state, ConverterFields, arena, 1, .{ .call = "jig.converter" });
    const name = hookLocation(state, arena);
    const kept = arena.create(LuaHook) catch outOfMemory(state);
    kept.* = .{ .host = host, .name = name, .function = fields.convert.ref };
    builder.converter(.{
        .name = name,
        .ctx = kept,
        .from = .{
            .mime = textsOf(state, arena, fields.from.mime),
            .lang = textsOf(state, arena, fields.from.lang),
        },
        .to = fields.to.text,
        .convert = convertWithLua,
    }) catch outOfMemory(state);
    return 0;
}

fn jigEmit(state_or_null: ?State) callconv(.c) c_int {
    return emitStart(state_or_null.?, false);
}

fn ctxEmit(state_or_null: ?State) callconv(.c) c_int {
    return emitStart(state_or_null.?, true);
}

fn emitStart(state: State, from_ctx: bool) c_int {
    const host = Host.of(state);
    var ns_len: usize = 0;
    const ns = c.luaL_checklstring(state, 1, &ns_len)[0..ns_len];
    var name_len: usize = 0;
    const name = c.luaL_checklstring(state, 2, &name_len)[0..name_len];
    validateNamespace(state, ns, "event");
    validateEventName(state, name, "event");

    if (c.lua_isnoneornil(state, 3)) {
        c.lua_settop(state, 2);
        c.lua_createtable(state, 0, 0);
    } else if (c.lua_type(state, 3) != c.LUA_TTABLE) {
        lua.raise(state, "emit: event must be a table", .{});
    } else {
        c.lua_settop(state, 3);
    }

    // Build full event name: "<namespace>.<name>".
    lua.pushString(state, ns);
    lua.pushString(state, ".");
    lua.pushString(state, name);
    c.lua_concat(state, 3); // slot 4: full_name

    _ = c.lua_rawgetp(state, c.LUA_REGISTRYINDEX, &custom_events_key); // slot 5: map
    c.lua_pushvalue(state, 4);
    if (c.lua_rawget(state, 5) != c.LUA_TTABLE) {
        c.lua_pushvalue(state, 3);
        return 1;
    }
    const count = c.lua_rawlen(state, -1); // slot 6: handlers
    if (count == 0) {
        c.lua_pushvalue(state, 3);
        return 1;
    }

    var ar: c.lua_Debug = undefined;
    if (c.lua_getstack(state, max_emit_stack_depth, &ar) != 0) {
        lua.raise(state, "emit: events nested too deep", .{});
    }

    // Stack: [1: ns, 2: name, 3: event, 4: full_name, 5: map, 6: handlers].
    // Target: [1: full_name, 2: event, 3: ctx, 4: handlers, 5: count].
    c.lua_copy(state, 4, 1);
    c.lua_copy(state, 3, 2);
    c.lua_copy(state, 6, 4);
    c.lua_settop(state, 4);
    if (from_ctx) {
        c.lua_pushvalue(state, c.lua_upvalueindex(2));
    } else {
        pushBase(state, host, .{}, 0);
    }
    c.lua_replace(state, 3);
    c.lua_pushinteger(state, @intCast(count));
    return emitLoop(state, 1);
}

fn emitLoop(state: State, start_index: c.lua_KContext) callconv(.c) c_int {
    const host = Host.of(state);
    const count = c.lua_tointegerx(state, 5, null);
    var index = start_index;
    while (index <= count) {
        c.lua_settop(state, 5);
        _ = c.lua_rawgeti(state, 4, index);
        _ = c.lua_rawgeti(state, 6, 2);
        c.lua_pushvalue(state, 3);
        c.lua_pushvalue(state, 2);
        const status = c.lua_pcallk(state, 2, 0, 0, index, emitAfter);
        if (status != c.LUA_OK) {
            handleEmitError(state, host, status);
        }
        index += 1;
    }
    c.lua_pushvalue(state, 2);
    return 1;
}

fn emitAfter(state_or_null: ?State, status: c_int, kctx: c.lua_KContext) callconv(.c) c_int {
    const state = state_or_null.?;
    const host = Host.of(state);
    if (status != c.LUA_OK and status != c.LUA_YIELD) {
        handleEmitError(state, host, status);
    }
    return emitLoop(state, kctx + 1);
}

fn handleEmitError(state: State, host: *Host, status: c_int) void {
    if (status == c.LUA_ERRMEM or host.vm.stopped != null) {
        _ = c.lua_error(state);
    }
    var msg_len: usize = 0;
    const msg_ptr = c.luaL_tolstring(state, -1, &msg_len);
    const msg = if (msg_ptr != null) msg_ptr[0..msg_len] else "Lua error";
    const full_name = lua.string(state, 1) orelse "event";
    _ = c.lua_rawgeti(state, 6, 1);
    const hook_name = lua.string(state, -1) orelse "lua";
    var buffer: [512]u8 = undefined;
    const text = std.mem.print(
        &buffer,
        "the hook {s} failed in {s}: {s}",
        .{ hook_name, full_name, msg },
    ) catch blk: {
        const prefix = std.mem.print(&buffer, "the hook {s} failed in {s}: ", .{ hook_name, full_name }) catch
            break :blk "a hook failed";
        const avail = buffer.len - prefix.len;
        const copy = @min(avail, msg.len);
        @memcpy(buffer[prefix.len .. prefix.len + copy], msg[0..copy]);
        break :blk buffer[0 .. prefix.len + copy];
    };
    if (host.sink) |sink| {
        sink.send(sink.ctx, .err, text);
    } else {
        host.note(.err, "{s}", .{text}) catch outOfMemory(state);
    }
}

fn setString(state: State, comptime key: [:0]const u8, text: []const u8) void {
    lua.pushString(state, text);
    c.lua_setfield(state, -2, key);
}

fn setStrings(state: State, comptime key: [:0]const u8, list: []const []const u8) void {
    c.lua_createtable(state, @intCast(list.len), 0);
    for (list, 1..) |text, index| {
        lua.pushString(state, text);
        c.lua_rawseti(state, -2, @intCast(index));
    }
    c.lua_setfield(state, -2, key);
}

fn pushCall(state: State, arena: Allocator, call: registry.Call) void {
    c.lua_createtable(state, 0, 4);
    setString(state, "name", protocol.dottedToolName(arena, call.name) catch outOfMemory(state));
    if (call.id.len > 0) setString(state, "id", call.id);
    setString(state, "origin", @tagName(call.origin));
    if (std.json.parseFromSliceLeaky(std.json.Value, arena, call.args_json, .{})) |args| {
        lua.pushJson(state, args);
        c.lua_setfield(state, -2, "args");
    } else |_| {}
}

const before_event_meta = "jig.before_event";
const before_tools_meta = "jig.before_tools";
const before_tool_meta = "jig.before_tool";
var before_state_key: u8 = 0;

const BeforeBox = struct {
    state: ?*BeforeState,
};

const ToolBox = struct {
    box: *BeforeBox,
    index: usize,
};

const BeforeState = struct {
    arena: Allocator,
    prompt: *registry.Prompt,
    prompt_touched: bool = false,
    tools_touched: bool = false,
    messages_touched: bool = false,
    tools_dirty: bool = false,
    slots: []ToolSlot = &.{},
    box: ?*BeforeBox = null,

    const ToolSlot = struct {
        exposed: bool = false,
        removed: bool = false,
        params_touched: bool = false,
        initial_params_json: ?[]const u8 = null,
        prompt_touched: bool = false,
    };

    fn toolIndex(self: *BeforeState, state: State, name: []const u8) ?usize {
        if (std.mem.findScalar(u8, name, '.') == null and std.mem.find(u8, name, "__") != null) return null;
        return self.prompt.tools.getIndex(protocol.internalToolName(self.arena, name) catch outOfMemory(state));
    }

    fn detach(self: *BeforeState) void {
        if (self.box) |box| {
            box.state = null;
            self.box = null;
        }
    }
};

fn initBeforeMeta(state: State) void {
    // Weak-keyed registry map associating lazy step_start tables with their Zig state.
    c.lua_createtable(state, 0, 0);
    c.lua_createtable(state, 0, 1);
    setString(state, "__mode", "k");
    _ = c.lua_setmetatable(state, -2);
    c.lua_rawsetp(state, c.LUA_REGISTRYINDEX, &before_state_key);

    registerBeforeMeta(state, before_event_meta, beforeEventIndex, beforeEventNewIndex, beforeEventPairs);
    registerBeforeMeta(state, before_tools_meta, beforeToolsIndex, beforeToolsNewIndex, beforeToolsPairs);
    registerBeforeMeta(state, before_tool_meta, beforeToolIndex, beforeToolNewIndex, beforeToolPairs);
}

fn registerBeforeMeta(
    state: State,
    comptime name: [:0]const u8,
    index_fn: c.lua_CFunction,
    newindex_fn: c.lua_CFunction,
    pairs_fn: c.lua_CFunction,
) void {
    _ = c.luaL_newmetatable(state, name);
    c.lua_pushcclosure(state, index_fn, 0);
    c.lua_setfield(state, -2, "__index");
    c.lua_pushcclosure(state, newindex_fn, 0);
    c.lua_setfield(state, -2, "__newindex");
    c.lua_pushcclosure(state, pairs_fn, 0);
    c.lua_setfield(state, -2, "__pairs");
    c.lua_settop(state, -2);
}

fn luaNext(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    c.lua_settop(state, 2);
    if (c.lua_next(state, 1) != 0) return 2;
    c.lua_pushnil(state);
    return 1;
}

fn bindBeforeMap(state: State, table_index: c_int, value_index: c_int) void {
    const abs_table = c.lua_absindex(state, table_index);
    const abs_value = c.lua_absindex(state, value_index);
    _ = c.lua_rawgetp(state, c.LUA_REGISTRYINDEX, &before_state_key);
    c.lua_pushvalue(state, abs_table);
    c.lua_pushvalue(state, abs_value);
    c.lua_rawset(state, -3);
    c.lua_settop(state, -2);
}

fn lookupBefore(comptime T: type, state: State, table_index: c_int) ?*T {
    const abs_table = c.lua_absindex(state, table_index);
    _ = c.lua_rawgetp(state, c.LUA_REGISTRYINDEX, &before_state_key);
    c.lua_pushvalue(state, abs_table);
    const kind = c.lua_rawget(state, -2);
    const ptr: ?*T = if (kind == c.LUA_TUSERDATA) @ptrCast(@alignCast(c.lua_touserdata(state, -1))) else null;
    c.lua_settop(state, -3);
    return ptr;
}

fn pairsReturn(state: State) c_int {
    c.lua_pushcclosure(state, luaNext, 0);
    c.lua_pushvalue(state, 1);
    c.lua_pushnil(state);
    return 3;
}

fn pushLazyToolsTable(state: State, before: *BeforeState, box_index: c_int) void {
    const abs_box = c.lua_absindex(state, box_index);
    const slots = before.arena.alloc(BeforeState.ToolSlot, before.prompt.tools.count()) catch outOfMemory(state);
    @memset(slots, .{});
    before.slots = slots;
    c.lua_createtable(state, 0, 0);
    _ = c.luaL_getmetatable(state, before_tools_meta);
    _ = c.lua_setmetatable(state, -2);
    bindBeforeMap(state, -1, abs_box);
}

fn pushLazyToolEntry(state: State, before: *BeforeState, box_index: c_int, index: usize) void {
    const abs_box = c.lua_absindex(state, box_index);
    const box: *BeforeBox = @ptrCast(@alignCast(c.lua_touserdata(state, abs_box).?));
    const definition = before.prompt.tools.values()[index];
    c.lua_createtable(state, 0, 1);
    setString(state, "description", definition.description);
    _ = c.luaL_getmetatable(state, before_tool_meta);
    _ = c.lua_setmetatable(state, -2);
    const raw = c.lua_newuserdatauv(state, @sizeOf(ToolBox), 1);
    const tool_box: *ToolBox = @ptrCast(@alignCast(raw.?));
    tool_box.* = .{ .box = box, .index = index };
    // Pin the BeforeBox userdata so GC cannot free it while this ToolBox is reachable.
    c.lua_pushvalue(state, abs_box);
    _ = c.lua_setiuservalue(state, -2, 1);
    bindBeforeMap(state, -2, -1);
    c.lua_settop(state, -2);
}

fn beforeEventIndex(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    const box = lookupBefore(BeforeBox, state, 1) orelse return 0;
    const before = box.state orelse return 0;
    const key = lua.string(state, 2) orelse return 0;
    if (std.mem.eql(u8, key, "prompt")) {
        if (before.prompt_touched) return 0;
        before.prompt_touched = true;
        pushSections(state, before.prompt.sections);
    } else if (std.mem.eql(u8, key, "tools")) {
        if (before.tools_touched) return 0;
        before.tools_touched = true;
        _ = c.lua_rawgetp(state, c.LUA_REGISTRYINDEX, &before_state_key);
        c.lua_pushvalue(state, 1);
        _ = c.lua_rawget(state, -2);
        const box_idx = c.lua_gettop(state);
        pushLazyToolsTable(state, before, box_idx);
        c.lua_remove(state, box_idx);
        c.lua_remove(state, box_idx - 1);
    } else if (std.mem.eql(u8, key, "messages")) {
        if (before.messages_touched) return 0;
        before.messages_touched = true;
        pushMessages(state, before.prompt.messages);
    } else return 0;
    lua.pushString(state, key);
    c.lua_pushvalue(state, -2);
    c.lua_rawset(state, 1);
    return 1;
}

fn pushMessages(state: State, messages: []const provider.Posted) void {
    lua.createArray(state, messages.len);
    for (messages, 1..) |message, index| {
        c.lua_createtable(state, 0, 2);
        if (message.name.len > 0) {
            lua.pushString(state, message.name);
            c.lua_setfield(state, -2, "name");
        }
        lua.pushString(state, message.text);
        c.lua_setfield(state, -2, "text");
        c.lua_rawseti(state, -2, @intCast(index));
    }
}

fn beforeEventNewIndex(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    if (lookupBefore(BeforeBox, state, 1)) |box| if (box.state) |before| {
        if (lua.string(state, 2)) |key| {
            if (std.mem.eql(u8, key, "prompt")) {
                before.prompt_touched = true;
            } else if (std.mem.eql(u8, key, "tools")) {
                before.tools_touched = true;
            } else if (std.mem.eql(u8, key, "messages")) {
                before.messages_touched = true;
            }
        }
    };
    c.lua_rawset(state, 1);
    return 0;
}

fn beforeEventPairs(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    if (lookupBefore(BeforeBox, state, 1)) |box| if (box.state) |before| {
        inline for (.{
            .{ "prompt", "prompt_touched" },
            .{ "tools", "tools_touched" },
            .{ "messages", "messages_touched" },
        }) |pair| {
            if (!@field(before, pair[1])) {
                _ = c.lua_getfield(state, 1, pair[0]);
                c.lua_settop(state, -2);
            }
        }
    };
    return pairsReturn(state);
}

fn beforeToolsIndex(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    const box = lookupBefore(BeforeBox, state, 1) orelse return 0;
    const before = box.state orelse return 0;
    const name = lua.string(state, 2) orelse return 0;
    const index = before.toolIndex(state, name) orelse return 0;
    const slot = &before.slots[index];
    if (slot.removed or slot.exposed) return 0;
    _ = c.lua_rawgetp(state, c.LUA_REGISTRYINDEX, &before_state_key);
    c.lua_pushvalue(state, 1);
    _ = c.lua_rawget(state, -2);
    const box_idx = c.lua_gettop(state);
    pushLazyToolEntry(state, before, box_idx, index);
    c.lua_remove(state, box_idx);
    c.lua_remove(state, box_idx - 1);
    slot.exposed = true;
    before.tools_dirty = true;
    c.lua_pushvalue(state, 2);
    c.lua_pushvalue(state, -2);
    c.lua_rawset(state, 1);
    return 1;
}

fn beforeToolsNewIndex(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    if (lookupBefore(BeforeBox, state, 1)) |box| if (box.state) |before| {
        before.tools_dirty = true;
        if (lua.string(state, 2)) |name| if (before.toolIndex(state, name)) |index| {
            const slot = &before.slots[index];
            if (c.lua_type(state, 3) == c.LUA_TNIL) {
                slot.removed = true;
                return 0;
            }
            slot.removed = false;
            slot.exposed = true;
            slot.params_touched = true;
            slot.initial_params_json = null;
            slot.prompt_touched = true;
        };
    };
    c.lua_rawset(state, 1);
    return 0;
}

fn beforeToolsPairs(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    if (lookupBefore(BeforeBox, state, 1)) |box| if (box.state) |before| {
        _ = c.lua_rawgetp(state, c.LUA_REGISTRYINDEX, &before_state_key);
        c.lua_pushvalue(state, 1);
        _ = c.lua_rawget(state, -2);
        const box_idx = c.lua_gettop(state);
        const offered = before.prompt.tools;
        for (offered.keys(), 0..) |name, index| {
            const slot = &before.slots[index];
            if (slot.removed or slot.exposed) continue;
            lua.pushString(state, protocol.dottedToolName(before.arena, name) catch outOfMemory(state));
            pushLazyToolEntry(state, before, box_idx, index);
            c.lua_rawset(state, 1);
            slot.exposed = true;
            before.tools_dirty = true;
        }
        c.lua_settop(state, -3);
    };
    return pairsReturn(state);
}

fn materializeToolParams(state: State, before: *BeforeState, entry_index: c_int, tool_index: usize) void {
    const definition = before.prompt.tools.values()[tool_index];
    const slot = &before.slots[tool_index];
    const source = if (definition.lua_parameters_json.len > 0)
        definition.lua_parameters_json
    else
        definition.parameters_json;
    const parameters = std.json.parseFromSliceLeaky(
        std.json.Value,
        before.arena,
        source,
        .{},
    ) catch |err| switch (err) {
        error.OutOfMemory => outOfMemory(state),
        else => std.json.Value{ .object = .empty },
    };
    lua.pushJson(state, parameters);
    slot.initial_params_json = encode(state, before.arena, -1, "parameters");
    slot.params_touched = true;
    lua.pushString(state, "parameters");
    c.lua_pushvalue(state, -2);
    c.lua_rawset(state, entry_index);
}

fn materializeToolPrompt(state: State, before: *BeforeState, entry_index: c_int, tool_index: usize) void {
    const definition = before.prompt.tools.values()[tool_index];
    const slot = &before.slots[tool_index];
    lua.push(state, definition.prompt);
    slot.prompt_touched = true;
    lua.pushString(state, "prompt");
    c.lua_pushvalue(state, -2);
    c.lua_rawset(state, entry_index);
}

fn beforeToolIndex(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    const tool_box = lookupBefore(ToolBox, state, 1) orelse return 0;
    const before = tool_box.box.state orelse return 0;
    const slot = &before.slots[tool_box.index];
    const key = lua.string(state, 2) orelse return 0;
    if (std.mem.eql(u8, key, "parameters")) {
        if (slot.params_touched) return 0;
        materializeToolParams(state, before, 1, tool_box.index);
        return 1;
    }
    if (std.mem.eql(u8, key, "prompt")) {
        if (slot.prompt_touched) return 0;
        materializeToolPrompt(state, before, 1, tool_box.index);
        return 1;
    }
    return 0;
}

fn beforeToolNewIndex(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    if (lookupBefore(ToolBox, state, 1)) |tool_box| if (tool_box.box.state) |before| {
        const slot = &before.slots[tool_box.index];
        if (lua.string(state, 2)) |key| {
            if (std.mem.eql(u8, key, "parameters")) {
                slot.params_touched = true;
                if (c.lua_type(state, 3) == c.LUA_TNIL) return 0;
            } else if (std.mem.eql(u8, key, "prompt")) {
                slot.prompt_touched = true;
                if (c.lua_type(state, 3) == c.LUA_TNIL) return 0;
            }
        }
    };
    c.lua_rawset(state, 1);
    return 0;
}

fn beforeToolPairs(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    if (lookupBefore(ToolBox, state, 1)) |tool_box| if (tool_box.box.state) |before| {
        const slot = &before.slots[tool_box.index];
        if (!slot.params_touched) {
            materializeToolParams(state, before, 1, tool_box.index);
            c.lua_settop(state, -2);
        }
        if (!slot.prompt_touched) {
            materializeToolPrompt(state, before, 1, tool_box.index);
            c.lua_settop(state, -2);
        }
    };
    return pairsReturn(state);
}

const HookRun = struct {
    hook: *const LuaHook,
    arena: Allocator = undefined,
    diagnostics: ?*registry.Diagnostics = null,
    about: tools.Context.Metadata = .{},
    prompt: ?*registry.Prompt = null,
    call: ?registry.Call = null,
    /// Stops a turn hook when the agent of the turn stops.
    run_abort: ?*const Latch = null,
    /// Teardown hooks bypass abort latches so cleanup finishes
    /// within the hook time budget after an interrupt.
    interruptible: bool = true,
    /// Whether the agent waits for the hook to end.
    blocks_agent: bool = true,
    result: ?*tools.Result = null,
    ui: ?*registry.Ui = null,
    change_directory: ?registry.DirectoryChange = null,
    surface_view: ?registry.SurfaceViewChange = null,
    converter_input: ?registry.Converter.Input = null,
    converter_output: ?registry.Converter.Output = null,
    reason: ?[]const u8 = null,
    work_end: agents.WorkEnd = .completed,
    wait: ?u32 = null,
    answered: Io.Event = .unset,
    before: ?BeforeState = null,

    fn dupe(self: *HookRun, state: State, text: []const u8) []const u8 {
        return self.arena.dupe(u8, text) catch outOfMemory(state);
    }

    /// Pushes the hook and its context.
    fn function(self: *HookRun, state: State) void {
        _ = c.lua_rawgeti(state, c.LUA_REGISTRYINDEX, self.hook.function);
        pushBase(state, self.hook.host, self.about, 0);
    }

    fn beforeStart(self: *HookRun, state: State) u16 {
        self.before = .{ .arena = self.arena, .prompt = self.prompt.? };
        const before = &self.before.?;
        c.lua_createtable(state, 0, 1);
        c.lua_pushinteger(state, before.prompt.step);
        c.lua_setfield(state, -2, "step");
        _ = c.luaL_getmetatable(state, before_event_meta);
        _ = c.lua_setmetatable(state, -2);
        const raw = c.lua_newuserdatauv(state, @sizeOf(BeforeBox), 0);
        const box: *BeforeBox = @ptrCast(@alignCast(raw.?));
        box.* = .{ .state = before };
        before.box = box;
        bindBeforeMap(state, -2, -1);
        c.lua_settop(state, -2);
        self.function(state);
        c.lua_pushvalue(state, 1);
        return 2;
    }

    fn beforeFinish(self: *HookRun, state: State, _: c_int) void {
        const prompt = self.prompt.?;
        const before = &self.before.?;
        if (before.prompt_touched) {
            lua.pushString(state, "prompt");
            if (c.lua_rawget(state, 1) != c.LUA_TTABLE) {
                lua.raise(state, "event.prompt must be a table", .{});
            }
            prompt.sections = readSections(state, self.arena, c.lua_gettop(state), "event.prompt", 0, 0);
            c.lua_settop(state, 1);
        }
        if (before.tools_touched) {
            lua.pushString(state, "tools");
            if (c.lua_rawget(state, 1) != c.LUA_TTABLE) {
                lua.raise(state, "event.tools must be a table", .{});
            }
            prompt.tools = self.readTools(state, before);
            c.lua_settop(state, 1);
        }
        if (before.messages_touched) {
            lua.pushString(state, "messages");
            if (c.lua_rawget(state, 1) != c.LUA_TTABLE) {
                lua.raise(state, "event.messages must be a table", .{});
            }
            prompt.messages = self.readMessages(state, c.lua_gettop(state));
        }
    }

    fn readMessages(self: *HookRun, state: State, table: c_int) []const provider.Posted {
        const len = c.lua_rawlen(state, table);
        if (len == 0) return &.{};
        const out = self.arena.alloc(provider.Posted, len) catch outOfMemory(state);
        for (out, 1..) |*slot, index| {
            const kind = c.lua_rawgeti(state, table, @intCast(index));
            defer c.lua_settop(state, table);
            switch (kind) {
                c.LUA_TSTRING => {
                    const raw = lua.string(state, -1) orelse "";
                    if (raw.len == 0) lua.raise(state, "event.messages[{d}] must not be empty", .{index});
                    slot.* = .{ .text = utf8Text(state, self.arena, raw) };
                },
                c.LUA_TTABLE => {
                    const entry = c.lua_gettop(state);
                    c.lua_pushnil(state);
                    while (c.lua_next(state, entry) != 0) {
                        c.lua_pop(state, 1);
                        if (c.lua_type(state, -1) != c.LUA_TSTRING) {
                            lua.raise(state, "event.messages[{d}] keys must be strings", .{index});
                        }
                        const key = lua.string(state, -1) orelse "";
                        if (!std.mem.eql(u8, key, "text") and !std.mem.eql(u8, key, "name")) {
                            lua.raise(state, "event.messages[{d}]: unknown field '{s}'", .{ index, key });
                        }
                    }
                    if (c.lua_getfield(state, entry, "text") != c.LUA_TSTRING) {
                        lua.raise(state, "event.messages[{d}].text must be a string", .{index});
                    }
                    const raw_text = lua.string(state, -1) orelse "";
                    if (raw_text.len == 0) lua.raise(state, "event.messages[{d}].text must not be empty", .{index});
                    const text = utf8Text(state, self.arena, raw_text);
                    c.lua_settop(state, entry);
                    const name: []const u8 = switch (c.lua_getfield(state, entry, "name")) {
                        c.LUA_TNIL => "",
                        c.LUA_TSTRING => blk: {
                            const raw = lua.string(state, -1) orelse "";
                            var who_buf: [36]u8 = undefined;
                            const who = std.mem.print(&who_buf, "event.messages[{d}]", .{index}) catch "event.messages";
                            library.validatePostName(state, raw, who);
                            break :blk self.arena.dupe(u8, raw) catch outOfMemory(state);
                        },
                        else => lua.raise(state, "event.messages[{d}].name must be a string", .{index}),
                    };
                    slot.* = .{ .name = name, .text = text };
                },
                else => lua.raise(state, "event.messages[{d}] must be a string or a table with text", .{index}),
            }
        }
        return out;
    }

    fn cleanup(ctx: *anyopaque) void {
        const self: *HookRun = @ptrCast(@alignCast(ctx));
        if (self.before) |*before| before.detach();
    }

    /// Reads the tools kept in the table on top of the stack in their offered order.
    fn readTools(self: *HookRun, state: State, before: *BeforeState) tools.Set {
        const list = c.lua_gettop(state);
        const offered = self.prompt.?.tools;
        const is_proxy = lookupBefore(BeforeBox, state, list) == before.box;
        if (is_proxy and !before.tools_dirty) return offered;

        c.lua_pushnil(state);
        while (c.lua_next(state, list) != 0) : (c.lua_settop(state, -2)) {
            const name = if (c.lua_type(state, -2) == c.LUA_TSTRING) lua.string(state, -2).? else "";
            if (before.toolIndex(state, name) == null)
                lua.raise(state, "event.tools.{s} is not a tool of the request", .{name});
        }
        var kept: tools.Set = .empty;
        for (offered.keys(), offered.values(), 0..) |offered_name, definition, index| {
            if (is_proxy) {
                const slot = &before.slots[index];
                if (!slot.exposed and !slot.removed) {
                    kept.put(self.arena, offered_name, definition) catch outOfMemory(state);
                    continue;
                }
                if (slot.removed) continue;
            }
            lua.pushString(state, protocol.dottedToolName(self.arena, offered_name) catch outOfMemory(state));
            const kind = c.lua_rawget(state, list);
            defer c.lua_settop(state, list);
            if (kind == c.LUA_TNIL) continue;
            if (kind != c.LUA_TTABLE) lua.raise(state, "event.tools.{s} must be a table", .{offered_name});
            const entry = c.lua_gettop(state);
            const who = self.arena.print("event.tools.{s}", .{offered_name}) catch outOfMemory(state);
            const lazy_slot: ?*const BeforeState.ToolSlot = if (lookupBefore(ToolBox, state, entry)) |tb|
                if (tb.box == before.box and tb.index == index) &before.slots[index] else null
            else
                null;
            var changed = definition;

            lua.pushString(state, "description");
            const desc_kind = if (lazy_slot != null) c.lua_rawget(state, entry) else c.lua_gettable(state, entry);
            if (desc_kind != c.LUA_TSTRING) {
                lua.raise(state, "{s}.description must be a string", .{who});
            }
            const desc = lua.string(state, -1).?;
            if (!std.mem.eql(u8, desc, definition.description)) {
                changed.description = utf8Text(state, self.arena, desc);
            }
            c.lua_settop(state, entry);

            self.readToolParams(state, entry, lazy_slot, who, &changed);
            c.lua_settop(state, entry);

            lua.pushString(state, "prompt");
            const prk = if (lazy_slot != null) c.lua_rawget(state, entry) else c.lua_gettable(state, entry);
            if (lazy_slot == null or prk != c.LUA_TNIL or lazy_slot.?.prompt_touched) {
                changed.prompt = self.readToolPrompt(state, prk, who);
            }
            kept.put(self.arena, offered_name, changed) catch outOfMemory(state);
        }
        return kept;
    }

    fn readToolParams(
        self: *HookRun,
        state: State,
        entry: c_int,
        lazy_slot: ?*const BeforeState.ToolSlot,
        who: []const u8,
        changed: *tools.Definition,
    ) void {
        lua.pushString(state, "parameters");
        const pk = if (lazy_slot != null) c.lua_rawget(state, entry) else c.lua_gettable(state, entry);
        if (lazy_slot != null and pk == c.LUA_TNIL and !lazy_slot.?.params_touched) return;
        if (pk != c.LUA_TTABLE) lua.raise(state, "{s}.parameters must be a table", .{who});
        const raw_parameters = encode(state, self.arena, -1, who);
        const unchanged = if (lazy_slot) |slot|
            slot.initial_params_json != null and std.mem.eql(u8, raw_parameters, slot.initial_params_json.?)
        else
            false;
        if (unchanged) return;
        const parameters = tools.schema.orderProperties(self.arena, raw_parameters) catch outOfMemory(state);
        const model_params = tools.schema.forModel(self.arena, parameters) catch outOfMemory(state);
        changed.parameters_json = model_params;
        changed.lua_parameters_json = if (model_params.ptr == parameters.ptr) "" else parameters;
    }

    fn readToolPrompt(self: *HookRun, state: State, kind: c_int, who: []const u8) []const []const u8 {
        if (kind != c.LUA_TTABLE) lua.raise(state, "{s}.prompt must be a list of strings", .{who});
        const lines = self.arena.alloc([]const u8, c.lua_rawlen(state, -1)) catch outOfMemory(state);
        for (lines, 1..) |*line, position| {
            if (c.lua_rawgeti(state, -1, @intCast(position)) != c.LUA_TSTRING) {
                lua.raise(state, "{s}.prompt must be a list of strings", .{who});
            }
            line.* = utf8Text(state, self.arena, lua.string(state, -1).?);
            c.lua_settop(state, -2);
        }
        return lines;
    }

    fn attachStart(self: *HookRun, state: State) u16 {
        const ui = self.ui.?;
        c.lua_createtable(state, 0, 3);
        setString(state, "name", ui.name);
        setStrings(state, "accept", ui.accept);
        const options = std.json.parseFromSliceLeaky(
            std.json.Value,
            self.arena,
            ui.options_json,
            .{},
        ) catch |err| switch (err) {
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
        var out: Io.Writer.Allocating = .init(self.arena);
        var encoder: lua.Encoder = .init(&out.writer);
        encoder.write(state, -1) catch |err| switch (err) {
            error.WriteFailed => outOfMemory(state),
            error.Unsupported => lua.raise(state, "ui.options: {s}", .{encoder.problem}),
        };
        self.ui.?.options_json = out.written();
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
        } else if (dialogId(state, -1)) |id| {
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
        if (result.details_json.len != 0) {
            if (std.json.parseFromSliceLeaky(std.json.Value, self.arena, result.details_json, .{})) |details| {
                lua.pushJson(state, details);
                c.lua_setfield(state, -2, "details");
            } else |_| {}
        }
        setString(state, "output", result.text);
        c.lua_pushboolean(state, @intFromBool(result.is_error));
        c.lua_setfield(state, -2, "is_error");
        self.function(state);
        c.lua_pushvalue(state, 1);
        return 2;
    }

    fn changeFinish(self: *HookRun, state: State, _: c_int) void {
        const result = self.result.?;
        if (c.lua_getfield(state, 1, "output") != c.LUA_TSTRING) {
            lua.raise(state, "event.output must be a string", .{});
        }
        const text = lua.string(state, -1).?;
        const is_error = c.lua_getfield(state, 1, "is_error") == c.LUA_TBOOLEAN and c.lua_toboolean(state, -1) != 0;
        const output_changed = !std.mem.eql(u8, text, result.text);

        _ = c.lua_getfield(state, 1, "details");
        const details_idx = c.lua_gettop(state);
        if (result.details_json.len != 0) {
            if (std.json.parseFromSliceLeaky(std.json.Value, self.arena, result.details_json, .{})) |orig| {
                lua.pushJson(state, orig);
            } else |_| {
                c.lua_pushnil(state);
            }
        } else {
            c.lua_pushnil(state);
        }
        const details_changed = !luaValuesEqual(state, details_idx, -1, 0);
        c.lua_settop(state, -2);

        if (details_changed) {
            const new_details = if (c.lua_type(state, details_idx) == c.LUA_TNIL)
                ""
            else
                encode(state, self.arena, details_idx, "tool_result");
            if (output_changed) {
                result.* = tools.plainResult(self.arena, self.dupe(state, text), is_error);
                result.details_json = new_details;
            } else {
                result.details_json = new_details;
                result.is_error = is_error;
            }
        } else if (output_changed) {
            result.* = tools.plainResult(self.arena, self.dupe(state, text), is_error);
        } else {
            result.is_error = is_error;
        }
    }

    fn luaValuesEqual(state: State, a_idx: c_int, b_idx: c_int, depth: u8) bool {
        if (depth >= 64) return false;
        const a = c.lua_absindex(state, a_idx);
        const b = c.lua_absindex(state, b_idx);
        const ta = c.lua_type(state, a);
        if (ta != c.lua_type(state, b)) return false;
        if (ta != c.LUA_TTABLE) return c.lua_rawequal(state, a, b) != 0;
        if (c.lua_rawequal(state, a, b) != 0) return true;
        if (c.lua_checkstack(state, 4) == 0) return false;
        var count_a: usize = 0;
        c.lua_pushnil(state);
        while (c.lua_next(state, a) != 0) {
            count_a += 1;
            c.lua_pushvalue(state, -2);
            _ = c.lua_rawget(state, b);
            const same = luaValuesEqual(state, -2, -1, depth + 1);
            c.lua_settop(state, -3);
            if (!same) {
                c.lua_settop(state, -2);
                return false;
            }
        }
        var count_b: usize = 0;
        c.lua_pushnil(state);
        while (c.lua_next(state, b) != 0) {
            count_b += 1;
            c.lua_settop(state, -2);
        }
        return count_a == count_b;
    }

    fn emptyStart(self: *HookRun, state: State) u16 {
        self.function(state);
        c.lua_createtable(state, 0, 0);
        return 2;
    }

    fn quiescentStart(self: *HookRun, state: State) u16 {
        const count = self.emptyStart(state);
        setWorkEnd(state, self.work_end);
        return count;
    }

    fn stepEndStart(self: *HookRun, state: State) u16 {
        const count = self.emptyStart(state);
        if (self.about.request_usage) |used| {
            lua.push(state, used);
            c.lua_setfield(state, -2, "usage");
        }
        return count;
    }

    fn emptyFinish(_: *HookRun, _: State, _: c_int) void {}

    fn changeDirectoryStart(self: *HookRun, state: State) u16 {
        const change = self.change_directory.?;
        self.function(state);
        c.lua_createtable(state, 0, 2);
        setString(state, "old", change.old);
        setString(state, "new", change.new);
        return 2;
    }

    fn surfaceViewStart(self: *HookRun, state: State) u16 {
        const change = self.surface_view orelse unreachable;
        self.function(state);
        c.lua_createtable(state, 0, 2);
        setString(state, "id", change.id);
        lua_ui.pushSurfaceViews(state, change.views);
        c.lua_setfield(state, -2, "views");
        return 2;
    }

    fn converterStart(self: *HookRun, state: State) u16 {
        const input = self.converter_input.?;
        self.function(state);
        c.lua_createtable(state, 0, 6);
        const request = input.request;
        switch (request.source) {
            .mime => |mime| setString(state, "mime", mime),
            .lang => |lang| setString(state, "lang", lang),
        }
        if (request.path) |p| setString(state, "path", p);
        setString(state, "data", request.data);
        setString(state, "to", input.to);
        if (request.options) |options| {
            const value = std.json.parseFromSliceLeaky(std.json.Value, self.arena, options, .{}) catch |err| {
                if (err == error.OutOfMemory) outOfMemory(state);
                lua.raise(state, "converter: options are not valid JSON", .{});
            };
            lua.pushJson(state, value);
            c.lua_setfield(state, -2, "options");
        }
        if (request.ui) |ui| setString(state, "ui", ui);
        return 2;
    }

    fn converterFinish(self: *HookRun, state: State, results: c_int) void {
        const input = self.converter_input.?;
        keepFirst(state, results);
        const kind = c.lua_type(state, -1);
        if (kind == c.LUA_TNIL or kind == c.LUA_TNONE) return;
        if (kind == c.LUA_TSTRING) {
            const raw = lua.string(state, -1).?;
            if (raw.len > tools.content.max_image_bytes) {
                lua.raise(state, "converter: result exceeds size limit", .{});
            }
            self.converter_output = .{ .mime = input.to, .data = self.dupe(state, raw) };
            return;
        }
        if (kind != c.LUA_TTABLE) {
            lua.raise(state, "converter: result must be a string, table, or nil", .{});
        }
        const tbl = c.lua_gettop(state);

        var out_mime: []const u8 = input.to;
        const mime_kind = c.lua_getfield(state, tbl, "mime");
        if (mime_kind == c.LUA_TSTRING) {
            const raw = lua.string(state, -1).?;
            if (raw.len == 0) lua.raise(state, "converter: result.mime must not be empty", .{});
            out_mime = self.dupe(state, raw);
        } else if (mime_kind != c.LUA_TNIL) {
            lua.raise(state, "converter: result.mime must be a string", .{});
        }
        c.lua_settop(state, tbl);

        const data_kind = c.lua_getfield(state, tbl, "data");
        if (data_kind == c.LUA_TSTRING) {
            const raw = lua.string(state, -1).?;
            if (raw.len > tools.content.max_image_bytes) {
                lua.raise(state, "converter: result.data exceeds size limit", .{});
            }
            self.converter_output = .{ .mime = out_mime, .data = self.dupe(state, raw) };
            return;
        }
        if (data_kind != c.LUA_TNIL) {
            lua.raise(state, "converter: result.data must be a string", .{});
        }
        c.lua_settop(state, tbl);

        const path_kind = c.lua_getfield(state, tbl, "path");
        if (path_kind != c.LUA_TSTRING) {
            lua.raise(state, "converter: result requires data or path", .{});
        }
        const out_path = lua.string(state, -1).?;
        if (out_path.len == 0) {
            lua.raise(state, "converter: result.path must not be empty", .{});
        }
        self.converter_output = .{ .mime = out_mime, .path = self.dupe(state, out_path) };
    }

    /// Keeps a returned string as the prompt that continues the turn.
    fn promptFinish(self: *HookRun, state: State, results: c_int) void {
        keepFirst(state, results);
        if (c.lua_type(state, -1) == c.LUA_TSTRING) self.reason = self.dupe(state, lua.string(state, -1).?);
    }

    /// The latch that stops the hook: the call's, or else the turn's.
    fn abort(self: *const HookRun) ?*const Latch {
        if (!self.interruptible) return null;
        if (self.call) |call| if (call.abort) |latch| return latch;
        return self.run_abort;
    }

    fn run(
        self: *HookRun,
        comptime pushes: fn (self: *HookRun, state: State) u16,
        comptime reads: fn (self: *HookRun, state: State, results: c_int) void,
    ) error{ Lua, Interrupted, TimedOut }!void {
        const Steps = struct {
            fn start(ctx: *anyopaque, state: State) ?u16 {
                return pushes(@ptrCast(@alignCast(ctx)), state);
            }
            fn finish(ctx: *anyopaque, state: State, results: c_int) void {
                reads(@ptrCast(@alignCast(ctx)), state, results);
            }
            pub const cleanup = HookRun.cleanup;
        };
        const host = self.hook.host;
        errdefer if (self.wait) |id| {
            host.dropWait(id);
            self.wait = null;
        };
        var work: Host.Job = undefined;
        work.init(host, .hook, self.abort());
        defer work.deinit();
        work.blocks_agent = self.blocks_agent;
        host.runWith(&work, Steps, self) catch |err| {
            if (self.diagnostics) |d| d.set(work.message());
            if (work.request.stopped) |stop| return switch (stop) {
                .interrupted => error.Interrupted,
                .timed_out => error.TimedOut,
            };
            return err;
        };
        if (self.call != null) {
            if (work.request.stopped) |stop| return switch (stop) {
                .interrupted => error.Interrupted,
                .timed_out => error.TimedOut,
            };
        }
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
    work.init(host, .hook, null);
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
            if (std.mem.eql(
                u8,
                section.name,
                "jig",
            )) lua.raise(state, "jig.prompt cannot hold a section named jig", .{});
        }
        self.prompt.sections = std.mem.concat(
            self.arena,
            system_prompt.Section,
            &.{ self.prompt.sections, added },
        ) catch outOfMemory(state);
    }
};

fn pushSections(state: State, sections: []const system_prompt.Section) void {
    pushSectionsDepth(state, sections, 0);
}

fn pushSectionsDepth(state: State, sections: []const system_prompt.Section, depth: usize) void {
    if (depth >= max_depth) lua.raise(state, "the prompt is nested too deep", .{});
    c.luaL_checkstack(state, 4, "the prompt is nested too deep");
    c.lua_createtable(state, 0, @intCast(@min(sections.len, std.math.maxInt(c_int))));
    for (sections) |section| {
        lua.pushString(state, section.name);
        pushSectionsDepth(state, section.sections, depth + 1);
        for (section.lines, 1..) |line, position| {
            lua.pushString(state, line);
            c.lua_rawseti(state, -2, @intCast(position));
        }
        c.lua_rawset(state, -3);
    }
}

const max_depth = 16;

fn readSections(
    state: State,
    arena: Allocator,
    index: c_int,
    who: []const u8,
    depth: usize,
    lines: usize,
) []const system_prompt.Section {
    var visited: [max_depth]?*const anyopaque = @splat(null);
    return readSectionsChecked(state, arena, index, who, depth, lines, &visited);
}

fn readSectionsChecked(
    state: State,
    arena: Allocator,
    index: c_int,
    who: []const u8,
    depth: usize,
    lines: usize,
    visited: *[max_depth]?*const anyopaque,
) []const system_prompt.Section {
    if (depth == max_depth) lua.raise(state, "{s} is nested too deep", .{who});
    const ptr = c.lua_topointer(state, index);
    for (visited[0..depth]) |seen| {
        if (seen != null and seen == ptr) lua.raise(state, "{s} contains a cycle", .{who});
    }
    visited[depth] = ptr;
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
        out.append(
            arena,
            readSection(state, arena, c.lua_gettop(state), name, inner, depth + 1, visited),
        ) catch outOfMemory(state);
    }
    return out.items;
}

fn readSection(
    state: State,
    arena: Allocator,
    index: c_int,
    name: []const u8,
    who: []const u8,
    depth: usize,
    visited: *[max_depth]?*const anyopaque,
) system_prompt.Section {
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
    return .{
        .name = name,
        .lines = lines,
        .sections = readSectionsChecked(state, arena, index, who, depth, lines.len, visited),
    };
}

fn utf8Text(state: State, arena: Allocator, text: []const u8) []const u8 {
    if (std.unicode.utf8ValidateSlice(text)) return arena.dupe(u8, text) catch outOfMemory(state);
    return arena.print("{f}", .{std.unicode.fmtUtf8(text)}) catch outOfMemory(state);
}

fn stepStart(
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
        .run_abort = prompt.abort,
    };
    try run.run(HookRun.beforeStart, HookRun.beforeFinish);
}

fn stepEnd(
    ctx: ?*anyopaque,
    about: tools.Context.Metadata,
    diagnostics: *registry.Diagnostics,
) anyerror!void {
    var run: HookRun = .{
        .hook = @ptrCast(@alignCast(ctx.?)),
        .diagnostics = diagnostics,
        .about = about,
        .interruptible = false,
    };
    try run.run(HookRun.stepEndStart, HookRun.emptyFinish);
}

fn checkCall(
    ctx: ?*anyopaque,
    arena: Allocator,
    call: registry.Call,
) anyerror!?[]const u8 {
    var run: HookRun = .{
        .hook = @ptrCast(@alignCast(ctx.?)),
        .arena = arena,
        .call = call,
        .about = call.run,
    };
    try run.run(HookRun.checkStart, HookRun.checkFinish);
    if (run.wait) |id| return run.hook.host.awaitDialog(arena, id, &run.answered, run.abort());
    return run.reason;
}

fn changeResult(
    ctx: ?*anyopaque,
    arena: Allocator,
    call: registry.Call,
    result: *tools.Result,
) anyerror!void {
    var run: HookRun = .{
        .hook = @ptrCast(@alignCast(ctx.?)),
        .arena = arena,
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

fn turnStart(
    ctx: ?*anyopaque,
    about: tools.Context.Metadata,
    abort: ?*const Latch,
    diagnostics: *registry.Diagnostics,
) anyerror!void {
    var run: HookRun = .{
        .hook = @ptrCast(@alignCast(ctx.?)),
        .diagnostics = diagnostics,
        .about = about,
        .run_abort = abort,
    };
    try run.run(HookRun.emptyStart, HookRun.emptyFinish);
}

fn beforeTurnEnd(
    ctx: ?*anyopaque,
    arena: Allocator,
    about: tools.Context.Metadata,
    abort: ?*const Latch,
    diagnostics: *registry.Diagnostics,
) anyerror!?[]const u8 {
    var run: HookRun = .{
        .hook = @ptrCast(@alignCast(ctx.?)),
        .arena = arena,
        .diagnostics = diagnostics,
        .about = about,
        .run_abort = abort,
    };
    try run.run(HookRun.emptyStart, HookRun.promptFinish);
    return run.reason;
}

fn turnEnd(
    ctx: ?*anyopaque,
    about: tools.Context.Metadata,
    diagnostics: *registry.Diagnostics,
) anyerror!void {
    try observe(ctx, about, null, diagnostics, true);
}

fn agentQuiescent(
    ctx: ?*anyopaque,
    about: tools.Context.Metadata,
    end: agents.WorkEnd,
    abort: ?*const Latch,
    diagnostics: *registry.Diagnostics,
) anyerror!void {
    var run: HookRun = .{
        .hook = @ptrCast(@alignCast(ctx orelse return)),
        .diagnostics = diagnostics,
        .about = about,
        .run_abort = abort,
        .interruptible = abort != null,
        .blocks_agent = false,
        .work_end = end,
    };
    try run.run(HookRun.quiescentStart, HookRun.emptyFinish);
}

/// Runs a hook with an empty event. When `abort` is null, interrupts do not stop it.
fn observe(
    ctx: ?*anyopaque,
    about: tools.Context.Metadata,
    abort: ?*const Latch,
    diagnostics: *registry.Diagnostics,
    blocks_agent: bool,
) anyerror!void {
    var run: HookRun = .{
        .hook = @ptrCast(@alignCast(ctx.?)),
        .diagnostics = diagnostics,
        .about = about,
        .run_abort = abort,
        .interruptible = abort != null,
        .blocks_agent = blocks_agent,
    };
    try run.run(HookRun.emptyStart, HookRun.emptyFinish);
}

fn changedDirectory(
    ctx: ?*anyopaque,
    about: tools.Context.Metadata,
    change: registry.DirectoryChange,
    abort: ?*const Latch,
    diagnostics: *registry.Diagnostics,
) anyerror!void {
    var run: HookRun = .{
        .hook = @ptrCast(@alignCast(ctx.?)),
        .diagnostics = diagnostics,
        .about = about,
        .run_abort = abort,
        .change_directory = change,
    };
    try run.run(HookRun.changeDirectoryStart, HookRun.emptyFinish);
}

fn surfaceViewed(
    ctx: ?*anyopaque,
    about: tools.Context.Metadata,
    change: registry.SurfaceViewChange,
    abort: ?*const Latch,
    diagnostics: *registry.Diagnostics,
) anyerror!void {
    const raw = ctx orelse unreachable;
    var run: HookRun = .{
        .hook = @ptrCast(@alignCast(raw)),
        .diagnostics = diagnostics,
        .about = about,
        .run_abort = abort,
        .blocks_agent = false,
        .surface_view = change,
    };
    try run.run(HookRun.surfaceViewStart, HookRun.emptyFinish);
}

fn convertWithLua(
    ctx: ?*anyopaque,
    arena: Allocator,
    about: tools.Context.Metadata,
    input: registry.Converter.Input,
    abort: ?*const Latch,
    diagnostics: *registry.Diagnostics,
) anyerror!?registry.Converter.Output {
    var run: HookRun = .{
        .hook = @ptrCast(@alignCast(ctx.?)),
        .arena = arena,
        .diagnostics = diagnostics,
        .about = about,
        .run_abort = abort,
        .converter_input = input,
    };
    try run.run(HookRun.converterStart, HookRun.converterFinish);
    return run.converter_output;
}

const NotifyLevel = enum { info, warning, @"error" };

const NotifyFields = struct {
    level: ?NotifyLevel = null,
    alert: ?Alert = null,

    const Alert = union(enum) {
        /// Whether the alert shows the content of the notice.
        content: bool,
        given: Given,

        const Given = struct {
            title: lua.Text = .{},
            body: lua.Text,

            pub fn check(self: Given) ?[]const u8 {
                return if (self.body.text.len == 0) "body must not be empty" else null;
            }
        };

        pub fn fromLua(reader: *lua.Reader, path: *const lua.Path, index: c_int) Alert {
            return switch (c.lua_type(reader.state, index)) {
                c.LUA_TBOOLEAN => .{ .content = reader.value(bool, path, index) },
                c.LUA_TTABLE => .{ .given = reader.value(Given, path, index) },
                else => reader.mustBe(path, "a boolean or a table"),
            };
        }
    };
};

fn readNotifyContent(state: State, arena: Allocator) tools.content.Bundle {
    return switch (c.lua_type(state, 1)) {
        c.LUA_TNIL, c.LUA_TNONE => .{},
        c.LUA_TTABLE => if (c.lua_rawlen(state, 1) > 0) blk: {
            const block = lua.read(state, lua_ui.Title, arena, 1, .{ .setting = "jig.notify: content" }).block;
            const entries = arena.dupe(tools.content.Bundle.Entry, &.{
                .{ .mime = tools.content.mime_segments, .value = .{ .segments = block } },
            }) catch outOfMemory(state);
            break :blk .{ .entries = entries };
        } else blk: {
            const encoded = encode(state, arena, 1, "jig.notify");
            break :blk std.json.parseFromSliceLeaky(
                tools.content.Bundle,
                arena,
                encoded,
                .{ .ignore_unknown_fields = true },
            ) catch |err| switch (err) {
                error.OutOfMemory => outOfMemory(state),
                else => lua.raise(state, "jig.notify: invalid MIME bundle", .{}),
            };
        },
        else => blk: {
            var len: usize = 0;
            const text = c.luaL_checklstring(state, 1, &len)[0..len];
            if (text.len == 0) break :blk .{};
            break :blk tools.content.Bundle.initPlain(arena, text) catch outOfMemory(state);
        },
    };
}

fn notify(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    const host = Host.of(state);
    const arena = host.jobArena();

    const path: lua.Path = .{ .call = "jig.notify" };
    const listed = c.lua_type(state, 2) == c.LUA_TTABLE;
    if (listed and !c.lua_isnoneornil(state, 3)) {
        lua.raise(state, "jig.notify: expected at most one options table", .{});
    }
    const level_arg = if (listed)
        null
    else
        lua.read(state, ?NotifyLevel, arena, 2, .{ .setting = "jig.notify: level" });
    const fields = lua.read(state, ?NotifyFields, arena, if (listed) 2 else 3, path) orelse NotifyFields{};
    if (level_arg != null and fields.level != null) lua.raise(state, "jig.notify: level cannot be passed twice", .{});
    const level: tools.Notify.Level = switch (level_arg orelse fields.level orelse .info) {
        .info => .info,
        .warning => .warning,
        .@"error" => .err,
    };

    const content_bundle = readNotifyContent(state, arena);
    const alert: ?tools.Notify.Alert = if (fields.alert) |alert| switch (alert) {
        .content => |shown| if (shown) .{ .body = content_bundle.plainText() } else null,
        .given => |given| .{
            .title = if (given.title.text.len > 0) given.title.text else null,
            .body = given.body.text,
        },
    } else null;
    if (alert) |shown| if (shown.body.len == 0) {
        lua.raise(state, "jig.notify: alert = true requires non-empty content", .{});
    };

    if (host.sink) |sink| {
        if (content_bundle.entries.len == 0 and alert == null) return 0;
        sink.bundle(level, content_bundle, alert);
    } else {
        const text = if (content_bundle.entries.len > 0)
            content_bundle.plainText()
        else if (alert) |a|
            a.body
        else
            return 0;
        host.note(level, "{s}", .{text}) catch outOfMemory(state);
        host.notices.items[host.notices.items.len - 1].sent = true;
    }
    return 0;
}

fn osGetenv(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null orelse return 0;
    const host = Host.of(state);
    const name = lua.checkString(state, 1);
    const environ = host.environ orelse {
        c.lua_pushnil(state);
        return 1;
    };
    const value = environ.get(name) orelse {
        c.lua_pushnil(state);
        return 1;
    };
    lua.pushString(state, value);
    return 1;
}

fn varsGet(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    const host = Host.of(state);
    const arena = host.jobArena();
    const name = checkVarName(state, "jig.vars.get");
    const agent = lua.parseVarReadOptions(state, arena, 2, "jig.vars.get");
    if (agent) |id| {
        const get = host.core.agent_var orelse {
            c.lua_pushnil(state);
            lua.pushString(state, "no active session");
            return 2;
        };
        const value = get(host.core.ctx, arena, id, name) catch |err| switch (err) {
            error.UnknownAgent => return pushMissingAgent(state, id),
            error.OutOfMemory => outOfMemory(state),
        };
        return pushVar(state, host, value);
    }
    return pushVar(state, host, host.vars.get(arena, name) catch outOfMemory(state));
}

fn checkVarName(state: State, who: []const u8) []const u8 {
    if (c.lua_type(state, 1) != c.LUA_TSTRING) lua.raise(state, "{s}: name must be a string", .{who});
    const name = lua.string(state, 1).?;
    if (!std.unicode.utf8ValidateSlice(name)) lua.raise(state, "{s}: name must be valid UTF-8", .{who});
    return name;
}

fn checkVarValue(state: State, host: *Host, who: []const u8) ?[]const u8 {
    if (lua.isNull(state, 2)) return null;
    return switch (c.lua_type(state, 2)) {
        c.LUA_TNIL, c.LUA_TNONE => null,
        else => encode(state, host.jobArena(), 2, who),
    };
}

fn pushVar(state: State, host: *Host, json: ?[]const u8) c_int {
    if (json) |text| lua.pushJsonText(state, host.jobArena(), text) else c.lua_pushnil(state);
    return 1;
}

fn pushVars(state: State, host: *Host, json: []const u8) c_int {
    if (json.len > 0) lua.pushJsonText(state, host.jobArena(), json) else c.lua_createtable(state, 0, 0);
    return 1;
}

fn varsSet(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    const host = Host.of(state);
    const arena = host.jobArena();
    const name = checkVarName(state, "jig.vars.set");
    const json = checkVarValue(state, host, "jig.vars.set");
    const opts = lua.parseVarOptions(state, arena, 3, "jig.vars.set");
    if (opts.agent) |id| {
        const set = host.core.set_agent_var orelse {
            c.lua_pushnil(state);
            lua.pushString(state, "no active session");
            return 2;
        };
        set(host.core.ctx, id, name, json, opts.persist) catch |err| switch (err) {
            error.UnknownAgent => return pushMissingAgent(state, id),
            error.OutOfMemory => outOfMemory(state),
        };
        c.lua_pushboolean(state, 1);
        return 1;
    }
    host.vars.set(name, json, opts.persist) catch outOfMemory(state);
    c.lua_pushboolean(state, 1);
    return 1;
}

fn varsList(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    const host = Host.of(state);
    const arena = host.jobArena();
    const agent = lua.parseVarReadOptions(state, arena, 1, "jig.vars.list");
    if (agent) |id| {
        const list = host.core.agent_vars orelse {
            c.lua_pushnil(state);
            lua.pushString(state, "no active session");
            return 2;
        };
        const snapshot = list(host.core.ctx, arena, id) catch |err| switch (err) {
            error.UnknownAgent => return pushMissingAgent(state, id),
            error.OutOfMemory => outOfMemory(state),
        };
        return pushVars(state, host, snapshot);
    }
    return pushVars(state, host, host.vars.snapshot(arena) catch outOfMemory(state));
}

const TaskHandle = struct {
    task: ?*AsyncTask,
};

/// The state behind a `jig.Task` handle.
const AsyncTask = struct {
    host: *Host,
    /// The request that runs the task. Valid until `done` is set.
    request: *LuaActor.Request,
    kind: enum { child, owned },
    /// Keeps the handle alive until the task ends.
    ud_ref: c_int,
    canceled: bool = false,
    done: bool = false,
    result_count: c_int = 0,
    outcome: Outcome = .pending,
    err_text: ?[]u8 = null,

    const Outcome = enum { pending, ok, failed, canceled };

    fn cancel(self: *AsyncTask) void {
        if (self.done) return;
        self.canceled = true;
        self.host.lua_actor.cancelRequest(self.request);
    }

    fn isCanceled(self: *const AsyncTask) bool {
        return self.canceled or self.request.stopped == .interrupted or self.request.cancel.isSet();
    }

    fn showsFailure(self: *const AsyncTask) bool {
        return !self.isCanceled() and !self.request.awaited;
    }

    fn pushFunction(self: *const AsyncTask, state: State) void {
        assert(self.ud_ref != c.LUA_NOREF);
        _ = c.lua_rawgeti(state, c.LUA_REGISTRYINDEX, self.ud_ref);
        _ = c.lua_getiuservalue(state, -1, 2);
        c.lua_pushnil(state);
        _ = c.lua_setiuservalue(state, -3, 2);
        c.lua_remove(state, -2);
    }

    fn keepResults(self: *AsyncTask, state: State, results: c_int) void {
        self.result_count = results;
        if (results <= 0) return;
        const first = c.lua_gettop(state) - results + 1;
        _ = c.lua_rawgeti(state, c.LUA_REGISTRYINDEX, self.ud_ref);
        c.lua_createtable(state, results, 0);
        var i: c_int = 0;
        while (i < results) : (i += 1) {
            c.lua_pushvalue(state, first + i);
            c.lua_rawseti(state, -2, i + 1);
        }
        _ = c.lua_setiuservalue(state, -2, 1);
        c.lua_settop(state, -2);
    }

    /// Sets the outcome from the ended request and releases the handle.
    fn settle(self: *AsyncTask) void {
        const main = self.host.vm.main;
        const request = self.request;
        _ = c.lua_rawgeti(main, c.LUA_REGISTRYINDEX, self.ud_ref);
        c.lua_pushnil(main);
        _ = c.lua_setiuservalue(main, -2, 2);
        if (self.isCanceled()) {
            self.outcome = .canceled;
            self.result_count = 0;
            c.lua_pushnil(main);
            _ = c.lua_setiuservalue(main, -2, 1);
        } else if (request.failure) |failure| {
            self.outcome = .failed;
            self.result_count = 0;
            const msg = request.message() orelse failure;
            self.err_text = self.host.gpa.dupe(u8, msg) catch null;
        } else {
            self.outcome = .ok;
        }
        c.lua_settop(main, -2);
        c.luaL_unref(main, c.LUA_REGISTRYINDEX, self.ud_ref);
        self.ud_ref = c.LUA_NOREF;
        self.done = true;
    }

    fn destroy(self: *AsyncTask) void {
        const gpa = self.host.gpa;
        if (self.err_text) |text| gpa.free(text);
        switch (self.kind) {
            .owned => gpa.destroy(self),
            .child => {
                const child: *ChildTask = @alignCast(@fieldParentPtr("task", self));
                gpa.destroy(child);
            },
        }
    }
};

/// A task started by `ctx.async.all`, `race`, or `timeout`. It ends before its
/// caller.
const ChildTask = struct {
    task: AsyncTask,
    scratch: std.heap.ArenaAllocator,
    request: LuaActor.Request,
    parent_cancel: *const Latch,
    parent_abort: ?*const Latch,
    on_parent_cancel: Latch.Listener = .{},
    on_parent_abort: Latch.Listener = .{},
    owned: ?*Host.Job.Owned = null,
    watched: WatchedCall.List = .{},

    fn own(self: *ChildTask, work: *Host.Job.Owned) void {
        assert(work.next == null);
        work.next = self.owned;
        self.owned = work;
        self.request.teardown = teardown;
    }

    fn start(ctx: *anyopaque, state: State) ?u16 {
        const self: *ChildTask = @ptrCast(@alignCast(ctx));
        self.task.pushFunction(state);
        return 0;
    }

    fn finish(ctx: *anyopaque, state: State, results: c_int) void {
        const self: *ChildTask = @ptrCast(@alignCast(ctx));
        self.task.keepResults(state, results);
    }

    fn teardown(ctx: *anyopaque, io: Io) void {
        const self: *ChildTask = @ptrCast(@alignCast(ctx));
        while (self.owned) |work| {
            self.owned = work.next;
            work.end(work, io);
        }
        self.watched.deinit(self.task.host.gpa);
        self.watched = .{};
    }

    fn ended(request: *LuaActor.Request) void {
        const self: *ChildTask = @fieldParentPtr("request", request);
        const io = self.task.host.io;
        self.parent_cancel.unlisten(io, &self.on_parent_cancel);
        if (self.parent_abort) |abort| abort.unlisten(io, &self.on_parent_abort);
        self.task.settle();
        self.scratch.deinit();
    }
};

/// A running `ctx.async.start` task.
const TaskRun = struct {
    host: *Host,
    task: *AsyncTask,
    agent_id: ?[]const u8,
    arena: Allocator,

    fn start(ctx: *anyopaque, state: State) ?u16 {
        const self: *TaskRun = @ptrCast(@alignCast(ctx));
        const meta = self.metadata(state) orelse {
            self.task.canceled = true;
            return null;
        };
        self.task.pushFunction(state);
        pushBase(state, self.host, meta, 0);
        return 1;
    }

    /// Returns null when the host stops or the agent is gone.
    fn metadata(self: *TaskRun, state: State) ?tools.Context.Metadata {
        if (self.host.isTimersStopping()) return null;
        const owner = self.agent_id orelse return .{};
        const get = self.host.core.agent_metadata orelse return null;
        return get(self.host.core.ctx, self.arena, owner) catch outOfMemory(state);
    }

    fn finish(ctx: *anyopaque, state: State, results: c_int) void {
        const self: *TaskRun = @ptrCast(@alignCast(ctx));
        self.task.keepResults(state, results);
    }

    fn teardown(ctx: *anyopaque, io: Io) void {
        const self: *TaskRun = @ptrCast(@alignCast(ctx));
        const work: *Host.Job = @fieldParentPtr("request", self.task.request);
        work.endOwned(io);
    }
};

const TaskWaitCtx = struct {
    targets: [1]*LuaActor.Request,
    aw: LuaActor.AwaitState,
};

const WaitAnyCtx = struct {
    targets: []*LuaActor.Request,
    aw: LuaActor.AwaitState,
};

fn checkTaskHandle(state: State, index: c_int, who: []const u8) *AsyncTask {
    const raw = c.luaL_testudata(state, index, task_meta) orelse
        lua.raise(state, "{s}: expected a jig.Task", .{who});
    const handle: *TaskHandle = @ptrCast(@alignCast(raw));
    return handle.task orelse lua.raise(state, "{s}: invalid task", .{who});
}

fn pushTaskOutcome(state: State, ud_index: c_int, task: *const AsyncTask) c_int {
    switch (task.outcome) {
        .ok => {
            c.luaL_checkstack(state, task.result_count + 2, "too many return values");
            c.lua_pushboolean(state, 1);
            if (task.result_count > 0) {
                _ = c.lua_getiuservalue(state, ud_index, 1);
                const tbl = c.lua_gettop(state);
                var i: c_int = 1;
                while (i <= task.result_count) : (i += 1) {
                    _ = c.lua_rawgeti(state, tbl, i);
                }
                c.lua_remove(state, tbl);
            }
            return 1 + task.result_count;
        },
        .failed => {
            c.lua_pushboolean(state, 0);
            lua.pushString(state, task.err_text orelse "out of memory");
            return 2;
        },
        .canceled => {
            c.lua_pushboolean(state, 0);
            lua.pushString(state, "canceled");
            return 2;
        },
        .pending => unreachable,
    }
}

/// Pushes a `jig.Task` handle for the function at index 1.
fn pushTaskHandle(state: State) *TaskHandle {
    const handle: *TaskHandle = @ptrCast(@alignCast(c.lua_newuserdatauv(state, @sizeOf(TaskHandle), 2)));
    handle.* = .{ .task = null };
    _ = c.luaL_setmetatable(state, task_meta);
    c.lua_pushvalue(state, 1);
    _ = c.lua_setiuservalue(state, -2, 2);
    return handle;
}

/// Starts the function at index 1 as a child task of the current request.
fn asyncStart(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null orelse return 0;
    const host = Host.of(state);
    assert(c.lua_type(state, 1) == c.LUA_TFUNCTION);
    if (!host.lua_actor.canWait(state)) {
        lua.raise(state, "ctx.async: cannot wait here", .{});
    }
    const parent = host.lua_actor.running orelse lua.raise(state, "ctx.async: cannot wait here", .{});
    if (parent.isCanceledTask()) {
        host.vm.raiseIfStopped(state);
    }
    if (parent.root().live_tasks >= LuaActor.max_live_tasks) {
        lua.raise(state, "ctx.async: too many live tasks", .{});
    }
    const handle = pushTaskHandle(state);
    c.lua_pushvalue(state, -1);
    const ud_ref = c.luaL_ref(state, c.LUA_REGISTRYINDEX);
    const child = host.gpa.create(ChildTask) catch {
        c.luaL_unref(state, c.LUA_REGISTRYINDEX, ud_ref);
        outOfMemory(state);
    };
    child.* = .{
        .task = .{ .host = host, .request = &child.request, .kind = .child, .ud_ref = ud_ref },
        .scratch = .init(host.gpa),
        .request = .{
            .kind = parent.kind,
            .ctx = child,
            .start = ChildTask.start,
            .finish = ChildTask.finish,
            .ended = ChildTask.ended,
            .arena = undefined,
        },
        .parent_cancel = &parent.cancel,
        .parent_abort = parent.abort,
    };
    child.request.arena = child.scratch.allocator();
    handle.task = &child.task;
    child.on_parent_cancel = .{ .latch = &child.request.cancel };
    child.parent_cancel.listen(host.io, &child.on_parent_cancel);
    if (child.parent_abort) |abort| {
        child.on_parent_abort = .{ .latch = &child.request.cancel };
        abort.listen(host.io, &child.on_parent_abort);
    }
    return host.lua_actor.spawnChildAndYield(state, parent, &child.request, afterAsyncStart, 0) catch unreachable;
}

/// `ctx.async.start(fn)`: runs `fn(ctx)` as a task of the ctx's agent, or of
/// the host when the ctx has no agent.
fn ctxAsyncStart(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null orelse return 0;
    const host = Host.of(state);
    const owner = lua.string(state, c.lua_upvalueindex(2));
    if (c.lua_type(state, 1) != c.LUA_TFUNCTION) {
        lua.raise(state, "ctx.async.start expects a function", .{});
    }
    const handle = pushTaskHandle(state);
    c.lua_pushvalue(state, -1);
    const ud_ref = c.luaL_ref(state, c.LUA_REGISTRYINDEX);
    const posted = createTask(host, owner, ud_ref) catch {
        c.luaL_unref(state, c.LUA_REGISTRYINDEX, ud_ref);
        outOfMemory(state);
    };
    const task = posted.run.task.task;
    switch (host.admitTask()) {
        .ok => {
            handle.task = task;
            host.post(posted, TaskRun, &posted.run.task);
        },
        .stopping => {
            handle.task = task;
            task.canceled = true;
            task.settle();
            posted.destroy();
        },
        .too_many => {
            posted.destroy();
            task.destroy();
            c.luaL_unref(state, c.LUA_REGISTRYINDEX, ud_ref);
            lua.raise(state, "ctx.async.start: too many tasks (limit {d})", .{max_tasks});
        },
    }
    return 1;
}

fn createTask(host: *Host, owner: ?[]const u8, ud_ref: c_int) Allocator.Error!*Host.Posted {
    const posted: *Host.Posted = try .create(host, .hook, null, null);
    errdefer posted.destroy();
    const arena = posted.work.scratch.allocator();
    const agent_id: ?[]const u8 = if (owner) |id| try arena.dupe(u8, id) else null;
    const task = try host.gpa.create(AsyncTask);
    task.* = .{ .host = host, .request = &posted.work.request, .kind = .owned, .ud_ref = ud_ref };
    posted.work.blocks_agent = false;
    posted.work.request.is_task = true;
    posted.run = .{ .task = .{ .host = host, .task = task, .agent_id = agent_id, .arena = arena } };
    return posted;
}

fn afterAsyncStart(_: ?State, _: c_int, _: c.lua_KContext) callconv(.c) c_int {
    return 1;
}

/// `task:done()`: returns whether the task has reached its terminal state.
fn taskDone(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null orelse return 0;
    const task = checkTaskHandle(state, 1, "task:done");
    c.lua_pushboolean(state, @intFromBool(task.done));
    return 1;
}

/// `task:cancel()`: cancels `task` without yielding. In a script, also cancels the
/// tasks that it started.
fn taskCancel(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null orelse return 0;
    const task = checkTaskHandle(state, 1, "task:cancel");
    task.cancel();
    return 0;
}

/// `task:wait()`: yields until `task` completes and returns `(ok, ...)`.
fn taskWait(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null orelse return 0;
    const host = Host.of(state);
    const task = checkTaskHandle(state, 1, "task:wait");
    if (!host.lua_actor.canWait(state)) {
        lua.raise(state, "task:wait: cannot wait here", .{});
    }
    const current = host.lua_actor.running orelse lua.raise(state, "task:wait: cannot wait here", .{});
    if (!task.done and task.request == current) {
        lua.raise(state, "task:wait: cannot wait on self", .{});
    }
    if (current.isCanceledTask()) {
        host.vm.raiseIfStopped(state);
        lua.raise(state, "canceled", .{});
    }
    if (task.done) return pushTaskOutcome(state, 1, task);
    c.lua_settop(state, 1);
    const wait_ctx = host.jobArena().create(TaskWaitCtx) catch outOfMemory(state);
    wait_ctx.* = .{
        .targets = .{task.request},
        .aw = .{ .targets = undefined },
    };
    wait_ctx.aw.targets = &wait_ctx.targets;
    return host.lua_actor.awaitTasks(state, &wait_ctx.aw, afterTaskWait, @intCast(@intFromPtr(wait_ctx)));
}

fn afterTaskWait(state_or_null: ?State, _: c_int, _: c.lua_KContext) callconv(.c) c_int {
    const state = state_or_null orelse return 0;
    const host = Host.of(state);
    host.vm.raiseIfStopped(state);
    const task = checkTaskHandle(state, 1, "task:wait");
    return pushTaskOutcome(state, 1, task);
}

/// `task:__close(err)`: cancels `task` and joins it if currently yieldable.
fn taskClose(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null orelse return 0;
    const host = Host.of(state);
    const raw = c.luaL_testudata(state, 1, task_meta) orelse return 0;
    const handle: *TaskHandle = @ptrCast(@alignCast(raw));
    const task = handle.task orelse return 0;
    if (task.done) return 0;
    task.cancel();
    if (task.done or !host.lua_actor.canWait(state)) return 0;
    const current = host.lua_actor.running orelse return 0;
    if (task.request == current) return 0;
    const is_descendant = task.request.isDescendantOf(current);
    if (current.isCanceled() and !is_descendant) return 0;
    c.lua_settop(state, 1);
    const wait_ctx = host.jobArena().create(TaskWaitCtx) catch outOfMemory(state);
    wait_ctx.* = .{
        .targets = .{task.request},
        .aw = .{
            .targets = undefined,
            .ignore_cancel = is_descendant,
        },
    };
    wait_ctx.aw.targets = &wait_ctx.targets;
    return host.lua_actor.awaitTasks(state, &wait_ctx.aw, afterTaskClose, @intCast(@intFromPtr(wait_ctx)));
}

fn afterTaskClose(_: ?State, _: c_int, _: c.lua_KContext) callconv(.c) c_int {
    return 0;
}

fn taskGc(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null orelse return 0;
    const raw = c.luaL_testudata(state, 1, task_meta) orelse return 0;
    const handle: *TaskHandle = @ptrCast(@alignCast(raw));
    const task = handle.task orelse return 0;
    handle.task = null;
    assert(task.done);
    task.destroy();
    return 0;
}

/// `ctx.async.waitany(...)`: yields until any given task completes and returns it.
fn asyncWaitAny(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null orelse return 0;
    const host = Host.of(state);
    const count = c.lua_gettop(state);
    if (count == 0) lua.raise(state, "ctx.async.waitany expects at least one task", .{});
    if (!host.lua_actor.canWait(state)) lua.raise(state, "ctx.async.waitany: cannot wait here", .{});
    const current = host.lua_actor.running orelse lua.raise(state, "ctx.async.waitany: cannot wait here", .{});
    if (current.isCanceledTask()) {
        host.vm.raiseIfStopped(state);
        lua.raise(state, "canceled", .{});
    }
    const arena = host.jobArena();
    const targets = arena.alloc(*LuaActor.Request, @intCast(count)) catch outOfMemory(state);
    var first_done: ?c_int = null;
    var i: c_int = 1;
    while (i <= count) : (i += 1) {
        const raw = c.luaL_testudata(state, i, task_meta) orelse
            lua.raise(state, "ctx.async.waitany expects task arguments", .{});
        const handle: *TaskHandle = @ptrCast(@alignCast(raw));
        const task = handle.task orelse lua.raise(state, "ctx.async.waitany expects task arguments", .{});
        if (!task.done and task.request == current) {
            lua.raise(state, "ctx.async.waitany: cannot wait on self", .{});
        }
        if (task.done) {
            if (first_done == null) first_done = i;
        } else {
            targets[@intCast(i - 1)] = task.request;
        }
    }
    if (first_done) |winner_idx| {
        c.lua_pushvalue(state, winner_idx);
        return 1;
    }
    const wait_ctx = arena.create(WaitAnyCtx) catch outOfMemory(state);
    wait_ctx.* = .{
        .targets = targets,
        .aw = .{ .targets = targets },
    };
    return host.lua_actor.awaitTasks(state, &wait_ctx.aw, afterWaitAny, @intCast(@intFromPtr(wait_ctx)));
}

fn afterWaitAny(state_or_null: ?State, _: c_int, context: c.lua_KContext) callconv(.c) c_int {
    const state = state_or_null orelse return 0;
    const host = Host.of(state);
    const wait_ctx: *WaitAnyCtx = @ptrFromInt(@as(usize, @intCast(context)));
    host.vm.raiseIfStopped(state);
    const winner = wait_ctx.aw.winner orelse unreachable;
    for (wait_ctx.targets, 1..) |target, idx| {
        if (target == winner) {
            c.lua_pushvalue(state, @intCast(idx));
            return 1;
        }
    }
    unreachable;
}

const testing = std.testing;

/// A host with a registry builder. Do not move it after `init`.
pub const TestHost = struct {
    arena_state: std.heap.ArenaAllocator,
    builder: registry.Registry.Builder,
    host: *Host,
    dir: tools.TestDir,
    /// The registry that `call` runs in, with every tool.
    made: registry.Registry = undefined,

    pub fn init(self: *TestHost, io: Io, options: Options) !void {
        self.arena_state = .init(testing.allocator);
        self.builder = try .init(self.arena_state.allocator());
        self.host = try Host.create(testing.allocator, io, &self.builder, options);
        self.host.vm.hook_cost = .fromMicroseconds(10);
        self.host.startBackground();
        self.dir = try .init(io);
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

    /// Runs `source`, which must produce no notice.
    pub fn loadClean(self: *TestHost, source: []const u8) !void {
        const before = self.host.notices.items.len;
        try self.load(source);
        if (self.host.notices.items.len > before) {
            std.debug.print("unexpected notice: {s}\n", .{self.host.notices.items[before].text});
            return error.TestUnexpectedResult;
        }
    }

    /// Runs `source`, which `abort` stops, and fails when it fails.
    pub fn loadWith(self: *TestHost, source: []const u8, abort: *const Latch) !void {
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

    fn callContext(self: *TestHost) tools.Context {
        self.made = self.builder.registry();
        var ctx = self.dir.context();
        ctx.runtime.?.tools = .{ .registry = &self.made };
        return ctx;
    }

    pub fn call(self: *TestHost, name: []const u8, args_json: []const u8) tools.Result {
        return self.made.call(self.callContext(), self.dir.arena(), name, args_json);
    }

    /// Calls a tool as the model does, so `tool_result` hooks change the result.
    fn callAsModel(self: *TestHost, name: []const u8, args_json: []const u8) tools.Result {
        return registry.callAsModel(&self.made, self.callContext(), self.dir.arena(), name, args_json);
    }

    /// The options that the ui_attach hooks make for the TUI.
    fn uiOptions(self: *TestHost) !std.json.ObjectMap {
        const arena = self.dir.arena();
        const ui = self.builder.registry().uiAttach(arena, .{ .name = "tui", .options_json = "{}" }, self.host.sink);
        return (try std.json.parseFromSliceLeaky(std.json.Value, arena, ui.options_json, .{})).object;
    }

    pub fn lastNotice(self: *TestHost) []const u8 {
        const items = self.host.notices.items;
        return if (items.len == 0) "" else items[items.len - 1].text;
    }
};

/// A command in the Lua global `gate`, which runs until other Lua code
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
            \\gate = {
            \\  "/bin/sh", "-c",
            \\  "touch started; for i in $(seq 500); do [ -e gate ] && exit 0; sleep 0.01; done; exit 1",
            \\}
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
    const deadline = Io.Clock.awake.now(t.dir.tmp.io).addDuration(.fromSeconds(5));
    while (Io.Dir.cwd().access(t.dir.tmp.io, path, .{})) |_| break else |_| {
        if (Io.Clock.awake.now(t.dir.tmp.io).compare(.gt, deadline)) return error.TestUnexpectedResult;
        try t.dir.tmp.io.sleep(.fromMilliseconds(1), .awake);
    }
}

test "Lua tool exposes schema, receives table args and returns text" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        try t.loadClean(
            \\jig.tool {
            \\  name = "greet",
            \\  description = "Greets.",
            \\  parameters = { type = "object", properties = { who = { type = "string" } }, required = { "who" } },
            \\  advance = function(ctx, args)
            \\    assert(ctx.tools.greet == nil)
            \\    return "hello " .. args.who .. " " .. #args.list
            \\  end,
            \\}
            \\jig.tool { name = "quiet", advance = function() end }
        );
        const made = t.builder.registry();
        const definitions = try made.definitions(t.dir.arena());
        try testing.expectEqual(tools.builtin.len + 2, definitions.count());
        try testing.expectEqualStrings("greet", definitions.keys()[tools.builtin.len]);
        const greet = definitions.values()[tools.builtin.len];
        try testing.expectEqualStrings("Greets.", greet.description);
        const schema = try std.json.parseFromSliceLeaky(std.json.Value, t.dir.arena(), greet.parameters_json, .{});
        try testing.expectEqualStrings(
            "string",
            schema.object.get("properties").?.object.get("who").?.object.get("type").?.string,
        );
        try testing.expectEqualStrings("who", schema.object.get("required").?.array.items[0].string);
        const quiet_schema = try std.json.parseFromSliceLeaky(
            std.json.Value,
            t.dir.arena(),
            definitions.values()[tools.builtin.len + 1].parameters_json,
            .{},
        );
        try testing.expectEqualStrings("object", quiet_schema.object.get("type").?.string);
        const quiet_props = quiet_schema.object.get("properties").?.object;
        try testing.expectEqual(1, quiet_props.count());
        try testing.expectEqualStrings("boolean", quiet_props.get("background").?.object.get("type").?.string);

        const result = t.call("greet", "{\"who\":\"you\",\"list\":[1,2,3]}");
        try testing.expect(!result.is_error);
        try testing.expectEqualStrings("hello you 3", result.text);
        try testing.expectEqualStrings("hello you 3", result.body[0].bundle.plain().?);
        try testing.expectEqualStrings("", t.call("quiet", "{}").text);
        try testing.expectEqual(0, c.lua_gettop(t.host.vm.state));
    }
}

test "a step rejects a result with an error and forwards a nested failure" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        try t.loadClean(
            \\jig.tool { name = "refuse", advance = function() return { id = 9 }, "no todo 9" end }
            \\jig.tool { name = "pass", advance = function(ctx, args) return ctx.tools.read.execute({ path =
            \\  "missing.txt"
            \\  }) end }
        );
        const refused = t.call("refuse", "{}");
        try testing.expect(refused.is_error);
        try testing.expect(std.mem.find(u8, refused.text, "an error cannot accompany") != null);
        try testing.expectEqualStrings("", refused.details_json);

        const passed = t.call("pass", "{}");
        try testing.expect(passed.is_error);
        try testing.expect(std.mem.find(u8, passed.text, "missing.txt") != null);
        try testing.expect(std.mem.find(u8, passed.text, "traceback") == null);
    }
}

test "execute error returns traceback and leaves VM usable" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        try t.loadClean(
            \\local count = 0
            \\jig.tool { name = "flaky", advance = function(_, args)
            \\  count = count + 1
            \\  if args.fail then error("it broke") end
            \\  return "call " .. count
            \\end }
        );
        const failed = t.call("flaky", "{\"fail\":true}");
        try testing.expect(failed.is_error);
        try testing.expectStringStartsWith(failed.text, "init.lua:4: it broke\nstack traceback:");
        try testing.expectEqualStrings(failed.text, failed.body[0].bundle.plain().?);
        try testing.expectEqualStrings("call 2", t.call("flaky", "{}").text);
        try testing.expect(t.call("flaky", "not json").is_error);
        try testing.expectEqualStrings("call 3", t.call("flaky", "{}").text);
        try testing.expectEqual(0, c.lua_gettop(t.host.vm.state));
    }
}

test "init file error reports notice while keeping earlier registrations" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        try t.load(
            \\jig.tool { name = "first", advance = function() return "one" end }
            \\error("stop here")
            \\jig.tool { name = "never", advance = function() return "no" end }
        );
        try testing.expectEqualStrings("init.lua:2: stop here", t.lastNotice());
        try t.host.loadSource("jig.tool { name = 'second' advance = }", "@other.lua");
        try testing.expectStringStartsWith(t.lastNotice(), "other.lua:1:");
        try t.host.loadSource("jig.tool { name = 'third', advance = function() return 'three' end }", "@third.lua");

        try testing.expectEqual(2, t.host.notices.items.len);
        try testing.expectEqualStrings("one", t.call("first", "{}").text);
        try testing.expectEqualStrings("three", t.call("third", "{}").text);
        try testing.expect(t.call("never", "{}").is_error);
        try testing.expect(t.call("second", "{}").is_error);
    }
}

test "a wrong argument to a jig function is an error that names the function and the field" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        const cases = [_][2][]const u8{
            .{ "jig.tool { advance = function() end }", "init.lua:1: jig.tool: name is required" },
            .{ "jig.tool { name = 'x' }", "init.lua:1: jig.tool: advance is required" },
            .{
                "jig.tool { name = 'x', advance = function() end, parameters = { f = print } }",
                "init.lua:1: jig.tool: parameters: a function, a thread or a userdata has no JSON form",
            },
            .{ "jig.json.decode('{')", "init.lua:1: jig.json.decode: the text is not JSON" },
        };
        for (cases) |case| {
            try t.load(case[0]);
            try testing.expectEqualStrings(case[1], t.lastNotice());
        }
        try t.load("jig.on('nope', function() end)");
        try testing.expect(std.mem.find(u8, t.lastNotice(), "invalid option 'nope'") != null);
        try testing.expectEqual(tools.builtin.len, t.builder.registry().tools.count());
    }
}

test "interrupted Lua tool stops promptly and leaves VM usable" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        try t.loadClean(
            \\jig.tool { name = "spin", advance = function(_, args)
            \\  while args.forever do end
            \\  return "done"
            \\end }
        );
        const Setter = struct {
            fn run(fn_io: Io, flag: *Latch) void {
                // ziglint-ignore: Z026
                Io.sleep(fn_io, .fromMilliseconds(50), .awake) catch {};
                flag.set(fn_io);
            }
        };
        var setter = try io.concurrent(Setter.run, .{ io, &t.dir.abort });
        const started: Io.Timestamp = .now(io, .awake);
        const result = t.call("spin", "{\"forever\":true}");
        setter.await(io);
        try testing.expect(result.is_error);
        try testing.expectStringStartsWith(result.text, "interrupted");
        try testing.expect(started.untilNow(io, .awake).nanoseconds < 5 * std.time.ns_per_s);

        t.dir.abort.reset();
        try testing.expectEqualStrings("done", t.call("spin", "{}").text);
    }
}

test "Lua tool exceeding memory limit fails cleanly and leaves VM usable" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{ .memory_limit = 512 * 1024 });
        defer t.deinit();
        try t.loadClean(
            \\jig.tool { name = "hoard", advance = function(_, args)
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
}

test "jig.json round-trips Lua values and JSON text" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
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
            \\for _, text in ipairs({ "{}", "[]", '[1,"a",false,null]', '{"a":[]}', '{"a":{"b":[{}]}}', "3", '"s"',
            \\  "true",
            \\  "null" }) do
            \\  assert(json.encode(json.decode(text)) == text, text)
            \\end
            \\local value = json.decode('{"list":[1,null,3],"gone":null}')
            \\assert(#value.list == 3 and value.list[2] == json.null and value.gone == nil)
            \\assert(not pcall(json.encode, { [1.5] = "x" }))
        );
    }
}

fn talkTool(_: *const tools.Tool, ctx: tools.Context, arena: Allocator, _: []const u8) tools.Result {
    ctx.show("part\n");
    var result = tools.plainResult(arena, "part\nsaid", false);
    result.rest = "said";
    return result;
}

const Shown = struct {
    gpa: Allocator,
    calls: std.ArrayList(u8) = .empty,

    fn output(self: *Shown) tools.Output {
        return .{ .ctx = self, .send = send };
    }

    fn send(ctx: *anyopaque, call_id: []const u8, text: []const u8) void {
        const self: *Shown = @ptrCast(@alignCast(ctx));
        // ziglint-ignore: Z026
        self.calls.print(self.gpa, "{s}: {s}", .{ call_id, text }) catch {};
    }
};

test "the output of a tool that a Lua tool runs shows in the call of the Lua tool" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        try t.builder.register(.{ .name = "talk", .description = "", .parameters_json = "{}", .execute = talkTool });
        try t.loadClean(
            \\jig.tool { name = "outer", advance = function(ctx)
            \\  return ctx.tools.talk.execute({}, ctx.output)
            \\end }
        );
        var shown: Shown = .{ .gpa = t.dir.arena() };
        t.made = t.builder.registry();
        var ctx = t.dir.context();
        ctx.runtime.?.tools = .{ .registry = &t.made };
        ctx.call.output = shown.output();
        ctx.call.call_id = "call-outer";
        const result = t.made.call(ctx, t.dir.arena(), "outer", "{}");
        try testing.expectEqualStrings("part\nsaid", result.text);
        try testing.expectEqualStrings("said", result.rest.?);
        try testing.expectEqualStrings("call-outer: part\n", shown.calls.items);
    }
}

test "jig.tool extends inherits renderers and plain replacement does not" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        const path = try t.dir.write("a.txt", "hello\n");
        try t.loadClean(
            \\jig.tool { extends = "read", advance = function(ctx, args)
            \\  return ctx.tools.read.execute(args, function(text) ctx.output(text:upper()) end)
            \\end }
            \\jig.tool { name = "loud", advance = function(ctx, args) return ctx.tools.read.execute(args) end }
            \\jig.tool { name = "write", advance = function(ctx, args) return ctx.tools.write.execute(args) end }
            \\assert(jig.tools.read.renderresult == nil and jig.tools.read.rendercall == nil)
        );
        const arena = t.dir.arena();
        const args = try arena.print("{{\"path\":\"{s}\"}}", .{path});
        const replaced = t.call("read", args);
        try testing.expectEqualStrings("1 line", try tools.content.plain(arena, replaced.summary));
        try testing.expectEqualStrings("1│ HELLO\n", replaced.text);
        try testing.expectEqualStrings("hello", std.mem.trimEnd(u8, replaced.body[0].bundle.plain().?, "\n"));
        try testing.expectEqual(@as(?u32, 1), replaced.body[0].file.?.start);
        const made = t.builder.registry();
        const call = (try made.renderCall(arena, .{ .cwd = t.dir.root }, "read", args)).?;
        try testing.expectEqualStrings("a.txt", try tools.content.plain(arena, call.summary));
        try testing.expectEqual(@as(usize, 0), t.call("loud", args).summary.len);

        const write_args = try arena.print("{{\"path\":\"{s}\",\"content\":\"hi\\n\"}}", .{path});
        const plain_call = (try made.renderCall(arena, .{ .cwd = t.dir.root }, "write", write_args)).?;
        try testing.expectEqualStrings(write_args, try tools.content.plain(arena, plain_call.summary));
        const plain_res = t.call("write", write_args);
        try testing.expectEqual(@as(usize, 0), plain_res.summary.len);
    }
}

test "a Lua tool that returns what ctx.tools gave passes on its images" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        const image = try t.dir.write("a.png", "\x89PNG\r\n\x1a\n");
        try t.loadClean(
            \\jig.tool { name = "look", advance = function(ctx, args) return ctx.tools.read.execute(args) end }
        );
        const shot = t.call("look", try t.dir.arena().print("{{\"path\":\"{s}\"}}", .{image}));
        try testing.expectEqual(@as(usize, 1), shot.images.len);
    }
}

test "ctx.tools exposes tool renderers as functions returning spans" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        const path = try t.dir.write("a.txt", "hello\n");
        try t.loadClean(
            \\jig.tool {
            \\  name = "look",
            \\  advance = function(ctx, args) return ctx.tools.read.execute(args) end,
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
        try testing.expectEqualStrings("hello", std.mem.trimEnd(u8, result.body[0].bundle.plain().?, "\n"));
        try testing.expectEqual(@as(?u32, 1), result.body[0].file.?.start);
        const made = t.builder.registry();
        const call = (try made.renderCall(arena, .{ .cwd = t.dir.root }, "look", args)).?;
        try testing.expectEqualStrings("look a.txt", try tools.content.plain(arena, call.summary));
        try testing.expectEqual(0, t.host.notices.items.len);
    }
}

test "ctx.tools own name renders as replaced tool and defaults to raw without renderers" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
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
            \\jig.tool { name = "plain", advance = function() return "text" end }
            \\jig.tool {
            \\  extends = "read",
            \\  rendercall = function(ctx, args)
            \\    local summary, open = ctx.tools.read.rendercall(args)
            \\    assert(open == nil, "an open read shows nothing more")
            \\    return join(summary, " ", ctx.tools.plain.rendercall({ a = 1 }))
            \\  end,
            \\}
            \\-- A second extension renders through the first.
            \\jig.tool {
            \\  extends = "read",
            \\  rendercall = function(ctx, args) return join("[", ctx.tools.read.rendercall(args), "]") end,
            \\  renderresult = function(ctx, result)
            \\    local _, body = ctx.tools.plain.renderresult({ result = "raw", output = "raw" })
            \\    return join(ctx.tools.read.renderresult(result), " ", body[1].bundle["text/plain"])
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
}

test "ctx.tools in a render function blocks execute and filters to allowed tools" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        try t.loadClean(
            \\jig.tool {
            \\  name = "masked",
            \\  advance = function() return "ok" end,
            \\  rendercall = function(ctx) return tostring(ctx.tools.read ~= nil and ctx.tools.edit == nil) end,
            \\}
            \\jig.tool { name = "runs", advance = function() return "ok" end, rendercall = function(ctx)
            \\  ctx.tools.read.execute({}) end }
            \\jig.tool { name = "late", advance = function() return "ok" end, renderresult = function(ctx)
            \\  ctx.tools.read.execute({}) end }
        );
        const arena = t.dir.arena();
        const made = t.builder.registry();
        const masked = (try made.renderCall(
            arena,
            .{ .tools = .{ .registry = &made, .policy = .{ .deny = &.{"edit"} } } },
            "masked",
            "{}",
        )).?;
        try testing.expectEqualStrings("true", try tools.content.plain(arena, masked.summary));

        _ = try made.renderCall(arena, .{}, "runs", "{}");
        try testing.expectStringEndsWith(
            t.lastNotice(),
            "ctx.tools.read.execute works only in advance, not in rendercall",
        );
        _ = t.call("late", "{}");
        try testing.expectStringEndsWith(
            t.lastNotice(),
            "ctx.tools.read.execute works only in advance, not in renderresult",
        );
    }
}

test "replacement Lua tool runs in place of read and calls original via ctx.tools" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        const path = try t.dir.write("a.txt", "hello\n");
        try t.loadClean(
            \\reads = 0
            \\jig.on("tool_call", function(_, call) if call.name == "read" then reads = reads + 1 end end)
            \\jig.tool { name = "read", description = "Reads, loudly.", advance = function(ctx, args)
            \\  local _, err = ctx.tools.read.execute(args, function(text) ctx.output(text:upper()) end)
            \\  if err then return "could not read: " .. err end
            \\end }
            \\-- A second replacement runs the first one.
            \\jig.tool { name = "read", advance = function(ctx, args)
            \\  ctx.output("[")
            \\  ctx.tools.read.execute(args, ctx.output)
            \\  ctx.output("]")
            \\end }
        );
        const made = t.builder.registry();
        try testing.expectEqual(tools.builtin.len, made.tools.count());
        try testing.expectEqualStrings("read", made.tools.keys()[0]);

        const result = t.call("read", try t.dir.arena().print("{{\"path\":\"{s}\"}}", .{path}));
        try testing.expect(!result.is_error);
        try testing.expectStringStartsWith(result.text, "[");
        try testing.expect(std.mem.find(u8, result.text, "HELLO") != null);
        try t.host.vm.run("assert(reads == 1, reads)", "=test");

        const failed = t.call("read", "{}");
        try testing.expect(!failed.is_error);
        try testing.expectStringStartsWith(failed.text, "[could not read: invalid arguments for read");
        try testing.expectEqual(0, c.lua_gettop(t.host.vm.state));
    }
}

test "replacement Lua tool for lua preserves nested call reporting and journal records" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        const path = try t.dir.write("note.txt", "hello\n");
        try t.loadClean(
            \\local orig = jig.tools.lua
            \\jig.tool {
            \\  name = "lua",
            \\  description = orig.description,
            \\  parameters = orig.parameters,
            \\  visibility = "direct",
            \\  advance = function(ctx, args)
            \\    return ctx.tools.lua.execute(args)
            \\  end,
            \\}
        );
        const made = t.builder.registry();
        const arena = t.dir.arena();
        const Recorder = struct {
            const Self = @This();
            calls: u32 = 0,
            starts: u32 = 0,
            results: u32 = 0,
            last_elapsed_ms: ?u64 = null,
            last_hidden: bool = true,
            last_parent_matched: bool = false,
            last_name_matched: bool = false,
            last_details_matched: bool = false,
            fn onCall(raw: *anyopaque, call: tools.CallEvent) void {
                const self: *Self = @ptrCast(@alignCast(raw));
                self.calls += 1;
                self.last_hidden = call.hidden;
                self.last_parent_matched = if (call.parent_call_id) |p| std.mem.eql(u8, p, "call-wrap") else false;
                self.last_name_matched = std.mem.eql(u8, call.name, "read");
            }
            fn onStart(raw: *anyopaque, _: []const u8, _: i64, _: []const tools.Action) void {
                const self: *Self = @ptrCast(@alignCast(raw));
                self.starts += 1;
            }
            fn onResult(raw: *anyopaque, res: tools.ResultEvent) void {
                const self: *Self = @ptrCast(@alignCast(raw));
                self.results += 1;
                self.last_elapsed_ms = res.elapsed_ms;
                self.last_details_matched = std.mem.find(u8, res.details, "\"offset\":1") != null;
            }
        };
        var rec: Recorder = .{};
        var ctx = t.dir.context();
        ctx.call.call_id = "call-wrap";
        ctx.runtime.?.tools = .{ .registry = &made };
        ctx.call.nested = .{
            .ctx = &rec,
            .on_call = Recorder.onCall,
            .on_start = Recorder.onStart,
            .on_result = Recorder.onResult,
        };
        const script = try arena.print("local res = jig.tools.read{{ path = \"{s}\" }}; print(res)", .{path});
        const args_json = try std.json.Stringify.valueAlloc(arena, .{ .script = script }, .{});
        const result = made.call(ctx, arena, "lua", args_json);
        try testing.expect(!result.is_error);
        try testing.expectEqual(@as(u32, 1), rec.calls);
        try testing.expectEqual(@as(u32, 1), rec.starts);
        try testing.expectEqual(@as(u32, 1), rec.results);
        try testing.expect(rec.last_elapsed_ms != null);
        try testing.expect(!rec.last_hidden);
        try testing.expect(rec.last_parent_matched);
        try testing.expect(rec.last_name_matched);
        try testing.expect(rec.last_details_matched);
    }
}

test "repeated ctx.tools.lua calls emit distinct monotonic nested call ids" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        const arena = t.dir.arena();
        const path = try t.dir.write("note.txt", "hi\n");
        const src = try arena.print(
            \\jig.tool {{
            \\  name = "looper",
            \\  advance = function(ctx)
            \\    local s = 'return jig.tools.read{{ path = "{s}" }}'
            \\    local a = ctx.tools.lua.execute({{ script = s }})
            \\    local b = ctx.tools.lua.execute({{ script = s }})
            \\    return a .. "|" .. b
            \\  end,
            \\}}
        , .{path});
        try t.loadClean(src);
        const made = t.builder.registry();
        const Recorder = struct {
            const Self = @This();
            arena: Allocator,
            ids: std.ArrayList([]const u8) = .empty,
            parents: std.ArrayList([]const u8) = .empty,

            fn onCall(raw: *anyopaque, call: tools.CallEvent) void {
                const self: *Self = @ptrCast(@alignCast(raw));
                const id = self.arena.dupe(u8, call.call_id) catch return;
                const parent = self.arena.dupe(u8, call.parent_call_id orelse "") catch return;
                self.ids.append(self.arena, id) catch return;
                self.parents.append(self.arena, parent) catch return;
            }
            fn onStart(_: *anyopaque, _: []const u8, _: i64, _: []const tools.Action) void {}
            fn onResult(_: *anyopaque, _: tools.ResultEvent) void {}
        };
        var rec: Recorder = .{ .arena = arena };
        var ctx = t.dir.context();
        ctx.call.call_id = "call-loop";
        ctx.runtime.?.tools = .{ .registry = &made };
        ctx.call.nested = .{
            .ctx = &rec,
            .on_call = Recorder.onCall,
            .on_start = Recorder.onStart,
            .on_result = Recorder.onResult,
        };
        const result = made.call(ctx, arena, "looper", "{}");
        try testing.expect(!result.is_error);
        try testing.expectEqual(@as(usize, 2), rec.ids.items.len);
        try testing.expectEqualStrings("call-loop/1", rec.ids.items[0]);
        try testing.expectEqualStrings("call-loop/2", rec.ids.items[1]);
        try testing.expectEqualStrings("call-loop", rec.parents.items[0]);
        try testing.expectEqualStrings("call-loop", rec.parents.items[1]);
    }
}

test "ctx.tools runs allowed tools through hooks without UI output" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        const path = try t.dir.write("a.txt", "hello\n");
        const Native = struct {
            fn seen(_: *const tools.Tool, ctx: tools.Context, arena: Allocator, args_json: []const u8) tools.Result {
                return tools.plainResult(
                    arena,
                    arena.print("{s} {s}", .{ if (ctx.call.hidden) "hidden" else "shown", args_json }) catch "",
                    false,
                );
            }
        };
        try t.builder.register(.{ .name = "seen", .description = "", .parameters_json = "{}", .execute = Native.seen });
        try t.loadClean(
            \\jig.on("tool_call", function(_, call) if call.name == "write" then return "no writing" end end)
            \\jig.tool { name = "probe", advance = function(ctx, args)
            \\  local text
            \\  local result, err = ctx.tools.read.execute({ path = args.path }, function(out) text = out end)
            \\  assert(text:find("hello") and err == nil and result.content:find("hello"), err)
            \\  local failed, message = ctx.tools.read.execute({})
            \\  assert(failed == nil and message:find("invalid arguments for read"), message)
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
        var ctx = t.dir.context();
        ctx.runtime.?.tools = .{ .registry = &made, .policy = .{ .deny = &.{"edit"} } };
        const result = made.call(ctx, t.dir.arena(), "probe", try t.dir.arena().print("{{\"path\":\"{s}\"}}", .{path}));
        try testing.expectEqualStrings("ok", result.text);
        try testing.expectEqualStrings("hello\n", try t.dir.read("a.txt"));
    }
}

test "ctx.set activity updates agent activity in tools and hooks and clears with nil" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        const Recorder = struct {
            agent: []const u8 = "",
            text: []const u8 = "",

            const Self = @This();

            fn deinit(self: *Self) void {
                testing.allocator.free(self.agent);
                testing.allocator.free(self.text);
                self.* = undefined;
            }

            fn setCore(ctx: *anyopaque, agent: []const u8, text: []const u8) void {
                const self: *Self = @ptrCast(@alignCast(ctx));
                testing.allocator.free(self.agent);
                testing.allocator.free(self.text);
                self.agent = testing.allocator.dupe(u8, agent) catch "";
                self.text = testing.allocator.dupe(u8, text) catch "";
            }

            fn setTool(ctx: *anyopaque, text: []const u8) void {
                const self: *Self = @ptrCast(@alignCast(ctx));
                testing.allocator.free(self.text);
                self.text = testing.allocator.dupe(u8, text) catch "";
            }
        };
        try t.loadClean(
            \\jig.tool {
            \\  name = "busy",
            \\  advance = function(ctx, args)
            \\    assert(ctx.activity == nil)
            \\    ctx.set("activity", args.text)
            \\    return "ok"
            \\  end,
            \\}
            \\jig.on("turn_start", function(ctx)
            \\  ctx.set("activity", "Starting run")
            \\end)
        );
        const made = t.builder.registry();
        var tool_rec: Recorder = .{};
        defer tool_rec.deinit();
        var ctx = t.dir.context();
        ctx.turn = .{ .activity = .{ .ctx = &tool_rec, .set = Recorder.setTool } };
        try testing.expectEqualStrings(
            "ok",
            made.call(ctx, t.dir.arena(), "busy", "{\"text\":\"Reading tests\"}").text,
        );
        try testing.expectEqualStrings("Reading tests", tool_rec.text);
        try testing.expectEqualStrings("ok", made.call(ctx, t.dir.arena(), "busy", "{}").text);
        try testing.expectEqualStrings("", tool_rec.text);

        var core_rec: Recorder = .{};
        defer core_rec.deinit();
        t.host.core.ctx = &core_rec;
        t.host.core.set_activity = Recorder.setCore;
        made.turnStart(.{ .agent_id = "s1/2" }, null, null);
        try testing.expectEqualStrings("s1/2", core_rec.agent);
        try testing.expectEqualStrings("Starting run", core_rec.text);
    }
}

test "jig.tools returns a fresh schema copy on each access" {
    var t: TestHost = undefined;
    try t.init(testing.io, .{});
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
        \\assert(bash.read_only == nil and next(bash.annotations) == nil)
        \\assert(jig.tools.read.read_only == nil and jig.tools.read.annotations.read_only == true)
        \\assert(jig.tools.read.visibility == "both" and jig.tools.cd.visibility == "direct")
        \\assert(jig.tools.lua.visibility == "direct")
        \\assert(jig.tools.read.annotations ~= jig.tools.read.annotations)
        \\jig.tool { name = "lookup", visibility = "lua",
        \\  advance = function() return "ok" end }
        \\assert(jig.tools.lookup.read_only == nil and jig.tools.lookup.visibility == "lua")
        \\jig.tool { name = "plain", advance = function() return "ok" end }
        \\assert(jig.tools.plain.read_only == nil and next(jig.tools.plain.annotations) == nil)
        \\jig.tool { name = "bash", description = bash.description, prompt = bash.prompt, parameters = parameters,
        \\  advance = function(ctx, args)
        \\    args.reason = nil
        \\    return ctx.tools.bash.execute(args)
        \\  end }
        \\assert(jig.tools.bash.parameters.properties.reason.type == "string")
    );
    const ran = t.call(
        "bash",
        try t.dir.arena().print(
            "{{\"command\":\"echo hi\",\"timeout\":5,\"cwd\":\"{s}\",\"reason\":\"greet\"}}",
            .{t.dir.root},
        ),
    );
    try testing.expect(!ran.is_error);
    try testing.expectStringStartsWith(ran.text, "hi\n[exit code 0, elapsed ");
    try testing.expect(std.mem.find(u8, ran.details_json, "\"code\":0") != null);
    try testing.expect(t.call("bash", "{\"command\":5}").is_error);

    var remote: tools.Tool = .{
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
    };
    const Provider = struct {
        fn list(ptr: *anyopaque, arena: Allocator) Allocator.Error![]const *const tools.Tool {
            const target: *tools.Tool = @ptrCast(@alignCast(ptr));
            return arena.dupe(*const tools.Tool, &.{target});
        }
        fn settle(_: *anyopaque, _: *Latch, _: Io.Duration) registry.Registry.Settled {
            return .ready;
        }
    };
    t.made = t.builder.registry();
    t.made.dynamic = .{ .ctx = &remote, .list = Provider.list, .settle = Provider.settle };
    t.host.tool_registry = &t.made;
    defer t.host.tool_registry = null;
    try t.loadClean(
        \\local info = jig.tools.mcp.search
        \\assert(info.read_only == nil)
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

test "nested Lua calls return two values and reject mixed errors" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        try t.loadClean(
            \\jig.tool { name = "counted", advance = function() return { count = 3 } end }
            \\jig.tool { name = "said", advance = function() return "done" end }
            \\jig.tool { name = "both", advance = function(ctx) ctx.output("one") return { n = 1 } end }
            \\jig.tool { name = "broken", advance = function() return nil, "failed" end }
            \\jig.tool { name = "flag", advance = function() return false end }
            \\jig.tool { name = "num", advance = function() return 42 end }
            \\jig.tool { name = "str_both", advance = function(ctx) ctx.output("model text") return "short" end }
            \\jig.tool { name = "wrap_said", advance = function(ctx) return ctx.tools.said.execute({}) end }
            \\jig.tool {
            \\  name = "partial_err",
            \\  advance = function() return "partial", "failed" end,
            \\  renderresult = function(_, r) return r.result .. ":" .. r.output end,
            \\}
            \\jig.tool {
            \\  name = "obj_err",
            \\  advance = function() return { id = 9 }, "boom" end,
            \\  renderresult = function(_, r) return tostring(r.result.id) .. ":" .. r.output end,
            \\}
            \\jig.tool {
            \\  name = "nil_err",
            \\  advance = function() return nil, "oops" end,
            \\  renderresult = function(_, r) return r.result .. ":" .. r.output end,
            \\}
            \\jig.tool { name = "probe", advance = function(ctx)
            \\  local function call(name) return table.pack(ctx.tools[name].execute({})) end
            \\  local got = call("counted")
            \\  assert(got.n == 2 and got[1].count == 3 and got[2] == nil)
            \\  got = call("said")
            \\  assert(got.n == 2 and got[1] == "done" and got[2] == nil)
            \\  got = call("both")
            \\  assert(got.n == 2 and got[1].n == 1 and got[2] == nil)
            \\  got = call("broken")
            \\  assert(got.n == 2 and got[1] == nil and got[2] == "failed")
            \\  got = call("flag")
            \\  assert(got[1] == false and got[2] == nil)
            \\  got = call("num")
            \\  assert(got[1] == 42 and got[2] == nil)
            \\  got = call("str_both")
            \\  assert(got[1] == "short" and got[2] == nil)
            \\  return "probed"
            \\end }
        );
        const counted = t.call("counted", "{}");
        try testing.expect(!counted.is_error);
        try testing.expectEqualStrings("{\"count\":3}", counted.text);
        try testing.expectEqualStrings("{\"count\":3}", counted.details_json);
        const said = t.call("said", "{}");
        try testing.expectEqualStrings("done", said.text);
        try testing.expectEqualStrings("", said.details_json);
        const wrapped = t.call("wrap_said", "{}");
        try testing.expectEqualStrings("done", wrapped.text);
        try testing.expectEqualStrings("", wrapped.details_json);
        const both = t.call("both", "{}");
        try testing.expectEqualStrings("one", both.text);
        try testing.expectEqualStrings("{\"n\":1}", both.details_json);
        const str_both = t.call("str_both", "{}");
        try testing.expectEqualStrings("model text", str_both.text);
        try testing.expectEqualStrings("\"short\"", str_both.details_json);
        const partial_err = t.call("partial_err", "{}");
        try testing.expect(partial_err.is_error);
        for ([_]tools.Result{ partial_err, t.call("obj_err", "{}") }) |invalid| {
            try testing.expect(invalid.is_error);
            try testing.expect(std.mem.find(u8, invalid.text, "an error cannot accompany") != null);
            try testing.expectEqualStrings("", invalid.details_json);
            try testing.expectEqual(0, invalid.summary.len);
        }
        const nil_err = t.call("nil_err", "{}");
        try testing.expect(nil_err.is_error);
        try testing.expectEqualStrings("oops:oops", nil_err.summary[0].text);
        const broken = t.call("broken", "{}");
        try testing.expect(broken.is_error);
        try testing.expectEqualStrings("failed", broken.text);
        const probe = t.call("probe", "{}");
        try testing.expect(!probe.is_error);
        try testing.expectEqualStrings("probed", probe.text);
    }
}

test "a Lua tool declares a result schema that jig.tools and its definition report" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        try t.loadClean(
            \\jig.tool { name = "counted",
            \\  result = { type = "object", properties = { count = { type = "integer" } } },
            \\  advance = function() return { count = 3 } end }
            \\jig.tool { name = "recounted", extends = "counted" }
            \\assert(jig.tools.counted.result.properties.count.type == "integer")
            \\assert(jig.tools.read.result.properties.content.type == "string")
            \\local ok, err = pcall(jig.tool, { name = "bad", result = "x", advance = function() end })
            \\assert(not ok and err:find("result must be a table"), err)
        );
        const made = t.builder.registry();
        const counted = made.find("counted").?.result_json;
        try testing.expect(std.mem.find(u8, counted, "\"count\":{\"type\":\"integer\"}") != null);
        try testing.expectEqualStrings(counted, made.find("recounted").?.result_json);
    }
}

test "the model reads what a Lua tool writes with ctx.output, then its error" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        try t.loadClean(
            \\jig.tool { name = "log", advance = function(ctx)
            \\  ctx.output("one ")
            \\  ctx.output("line\n")
            \\  ctx.output({ n = 2 })
            \\  return { code = 0 }
            \\end }
            \\jig.tool { name = "fails", advance = function(ctx)
            \\  ctx.output("building\n")
            \\  return nil, "exited with code 2"
            \\end }
            \\jig.tool { name = "raises", advance = function(ctx)
            \\  ctx.output("half a line")
            \\  error("boom")
            \\end }
            \\jig.tool { name = "silent", advance = function(ctx) ctx.output("said") end }
            \\jig.tool { name = "colored", advance = function(ctx) ctx.output("\27[31mred\27[0m") end }
            \\jig.tool { name = "steps",
            \\  advance = function(ctx, args, state)
            \\    if state == nil then ctx.output("first\n") return nil, nil, { n = 1 } end
            \\    ctx.output("second\n") return { done = true }
            \\  end,
            \\}
            \\jig.tool { name = "control",
            \\  advance = function(ctx, args, state)
            \\    if state == nil then ctx.output(("\1"):rep(50000)) return nil, nil, { n = 1 } end
            \\    ctx.output("end")
            \\  end,
            \\}
            \\jig.tool { name = "keeps", advance = function(ctx) saved = ctx.output end }
            \\jig.tool { name = "late", advance = function() saved("late") end }
            \\jig.tool { name = "bad", advance = function(ctx) ctx.output(print) end }
        );
        const log = t.call("log", "{}");
        try testing.expect(!log.is_error);
        try testing.expectEqualStrings("one line\n{\"n\":2}", log.text);
        try testing.expectEqualStrings("{\"code\":0}", log.details_json);
        const fails = t.call("fails", "{}");
        try testing.expect(fails.is_error);
        try testing.expectEqualStrings("building\nexited with code 2", fails.text);
        const raises = t.call("raises", "{}");
        try testing.expect(raises.is_error);
        try testing.expectStringStartsWith(raises.text, "half a line\n");
        try testing.expect(std.mem.find(u8, raises.text, "boom") != null);
        try testing.expectEqualStrings("said", t.call("silent", "{}").text);
        try testing.expectEqualStrings("red", t.call("colored", "{}").text);
        const steps = t.call("steps", "{}");
        try testing.expectEqualStrings("first\nsecond\n", steps.text);
        try testing.expectEqualStrings("{\"done\":true}", steps.details_json);
        const control = t.call("control", "{}");
        try testing.expect(!control.is_error);
        try testing.expectStringEndsWith(control.text, "\x01end");
        _ = t.call("keeps", "{}");
        const late = t.call("late", "{}");
        try testing.expect(late.is_error);
        try testing.expect(std.mem.find(u8, late.text, "ctx.output: tool call is no longer running") != null);
        try testing.expect(t.call("bad", "{}").is_error);
    }
}

test "a job of a Lua tool holds its output once, then its error" {
    var t: TestHost = undefined;
    try t.init(testing.io, .{});
    defer t.deinit();
    try t.loadClean(
        \\jig.tool { name = "log", advance = function(ctx) ctx.output("one\ntwo") return { code = 0 } end }
        \\jig.tool { name = "fails", advance = function(ctx) ctx.output("half") return nil, "failed" end }
        \\jig.tool { name = "plain", advance = function() return "text" end }
        \\jig.tool { name = "steps",
        \\  advance = function(ctx, args, state)
        \\    if state == nil then ctx.output("first\n") return nil, nil, { n = 1 } end
        \\    ctx.output("second\n") return { done = true }
        \\  end,
        \\}
        \\jig.tool { name = "long", advance = function(ctx)
        \\  ctx.output((("x"):rep(99) .. "\n"):rep(600))
        \\end }
    );
    const made = t.builder.registry();
    var jobs: tools.Jobs = .init(testing.allocator, testing.io);
    defer jobs.deinit();
    t.host.jobs = &jobs;
    defer t.host.jobs = null;
    var ctx = t.dir.context();
    ctx.runtime = .{ .direct_jobs = &jobs, .tools = .{ .registry = &made } };
    ctx.env.metadata = .{ .agent = &agents.default, .agent_id = "agent-a" };

    const cases = [_]struct { name: []const u8, output: []const u8 }{
        .{ .name = "log", .output = "one\ntwo" },
        .{ .name = "fails", .output = "half\nfailed" },
        .{ .name = "plain", .output = "text" },
        .{ .name = "steps", .output = "first\nsecond\n" },
    };
    for (cases, 1..) |case, id| {
        const started = made.call(ctx, t.dir.arena(), case.name, "{\"background\":true}");
        try testing.expect(!started.is_error);
        const wait_args = try t.dir.arena().print("{{\"id\":{d},\"timeout\":5}}", .{id});
        const waited = made.call(ctx, t.dir.arena(), "job__wait", wait_args);
        const end = std.mem.find(u8, waited.text, "\n[job") orelse return error.TestUnexpectedResult;
        const output = std.mem.trimEnd(u8, waited.text[0..end], "\n");
        try testing.expectEqualStrings(std.mem.trimEnd(u8, case.output, "\n"), output);
    }

    t.dir.call_id = "call-1";
    t.dir.spill = .{ .dir = t.dir.tmp.dir, .sub_path = "output", .path = "/abs/output" };
    ctx.env.spill = t.dir.spill;
    ctx.call.call_id = "call-1";
    try testing.expect(!made.call(ctx, t.dir.arena(), "long", "{\"background\":true}").is_error);
    const waited = made.call(ctx, t.dir.arena(), "job__wait", "{\"id\":5,\"timeout\":5}");
    try testing.expect(std.mem.find(u8, waited.text, "/abs/output/call-1.txt") != null);
}

test "a call of ctx.tools passes the output of any tool to its function" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        try t.loadClean(
            \\jig.tool { name = "log", advance = function(ctx)
            \\  ctx.output("a\n")
            \\  ctx.output({ n = 2 })
            \\  ctx.output("b\n")
            \\  return { code = 0 }
            \\end }
            \\jig.tool { name = "data", advance = function() return { count = 3 } end }
            \\jig.tool { name = "fails", advance = function(ctx) ctx.output("x\n") return nil, "failed" end }
            \\jig.tool { name = "forwards", advance = function(ctx) return ctx.tools.log.execute({}, ctx.output) end }
            \\jig.tool { name = "forwards_data", advance = function(ctx)
            \\  return ctx.tools.data.execute({}, ctx.output)
            \\end }
            \\jig.tool { name = "forwards_error", advance = function(ctx)
            \\  return ctx.tools.fails.execute({}, ctx.output)
            \\end }
            \\jig.tool { name = "halts", advance = function(ctx) ctx.output("half") return nil, "failed" end }
            \\jig.tool { name = "forwards_half", advance = function(ctx)
            \\  local chunks = {}
            \\  local r, err = ctx.tools.halts.execute({}, function(v)
            \\    chunks[#chunks + 1] = v
            \\    ctx.output(v)
            \\  end)
            \\  assert(#chunks == 1 and chunks[1] == "half", #chunks)
            \\  return r, err
            \\end }
            \\jig.tool { name = "co_out", advance = function(ctx)
            \\  local ok, err = pcall(coroutine.wrap(function() ctx.output("nope") end))
            \\  assert(not ok and err:find("coroutine", 1, true) ~= nil, err)
            \\  return "clean"
            \\end }
            \\jig.tool { name = "watch_co_out", advance = function(ctx)
            \\  local seen = {}
            \\  local r, err = ctx.tools.co_out.execute({}, function(v) seen[#seen + 1] = v end)
            \\  assert(err == nil and r == "clean" and #seen == 1 and seen[1] == "clean", r)
            \\  return r
            \\end }
            \\jig.tool { name = "shout", extends = "log", advance = function(ctx)
            \\  return ctx.tools.log.execute({}, function(value)
            \\    if type(value) == "string" then ctx.output(value:upper()) end
            \\  end)
            \\end }
            \\jig.tool { name = "shout_again", extends = "shout", advance = function(ctx)
            \\  return ctx.tools.shout.execute({})
            \\end }
            \\jig.tool { name = "drops", advance = function(ctx) return ctx.tools.log.execute({}) end }
            \\jig.tool { name = "stops", advance = function(ctx)
            \\  local seen = {}
            \\  local result, err = ctx.tools.log.execute({}, function(value)
            \\    seen[#seen + 1] = value
            \\    if type(value) == "table" then return { stopped = value.n } end
            \\  end)
            \\  assert(err == nil and #seen == 2 and seen[1] == "a\n")
            \\  return result
            \\end }
        );
        const forwards = t.call("forwards", "{}");
        try testing.expectEqualStrings("a\n{\"n\":2}b\n", forwards.text);
        try testing.expectEqualStrings("{\"code\":0}", forwards.details_json);
        try testing.expectEqualStrings("{\"count\":3}", t.call("forwards_data", "{}").text);
        const failed = t.call("forwards_error", "{}");
        try testing.expect(failed.is_error);
        try testing.expectEqualStrings("x\nfailed", failed.text);
        try testing.expectEqualStrings("half\nfailed", t.call("forwards_half", "{}").text);
        try testing.expectEqualStrings("clean", t.call("watch_co_out", "{}").text);
        try testing.expectEqualStrings("A\nB\n", t.call("shout", "{}").text);
        try testing.expectEqualStrings("A\nB\n", t.call("shout_again", "{}").text);
        try testing.expectEqualStrings("{\"code\":0}", t.call("drops", "{}").text);
        const stops = t.call("stops", "{}");
        try testing.expect(!stops.is_error);
        try testing.expectEqualStrings("{\"stopped\":2}", stops.text);
    }
}

test "rendercall and renderresult customize collapsed, open, nil and default tool display" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        try t.loadClean(
            \\jig.tool {
            \\  name = "fetch",
            \\  advance = function(ctx) ctx.output("line 1\nline 2") return { lines = 2 } end,
            \\  rendercall = function(ctx, args) return args.url .. " from " .. ctx.cwd end,
            \\  renderresult = function(_, result) return result.result.lines .. " lines", "all: " .. result.output end,
            \\}
            \\jig.tool { name = "plain", advance = function() return "a\nb" end }
            \\jig.tool { name = "both", advance = function() return "" end, rendercall = function(_, args) return
            \\  "a query", "SELECT " .. args.q end }
            \\jig.tool { name = "short", advance = function() return "x" end, renderresult = function(_, result) return
            \\  result.result == result.output and "1 line" end }
            \\jig.tool { name = "quiet", advance = function() return "y" end, rendercall = function() end,
            \\  renderresult =
            \\  function() end }
            \\jig.tool {
            \\  name = "js_part",
            \\  advance = function() return "" end,
            \\  rendercall = function(_, args)
            \\    return "js", { { bundle = { ["text/javascript"] = args.code } } }
            \\  end,
            \\}
        );
        const made = t.builder.registry();
        const arena = t.dir.arena();
        const shown = (try made.renderCall(arena, .{ .cwd = "/work" }, "fetch", "{\"url\":\"https://example.com\"}")).?;
        try testing.expectEqualStrings("https://example.com from /work", shown.summary[0].text);
        try testing.expectEqual(@as(usize, 0), shown.body.len);
        try testing.expectEqualStrings("{}", (try made.renderCall(arena, .{}, "plain", "{}")).?.summary[0].text);
        const both = (try made.renderCall(arena, .{}, "both", "{\"q\":\"1\"}")).?;
        try testing.expectEqualStrings("a query", both.summary[0].text);
        try testing.expectEqualStrings("SELECT 1", both.body[0].bundle.plain().?);
        const js = (try made.renderCall(arena, .{}, "js_part", "{\"code\":\"let x = 1\"}")).?;
        try testing.expectEqual(@as(usize, 1), js.body.len);
        try testing.expectEqualStrings("text/javascript", js.body[0].bundle.entries[0].mime);
        try testing.expectEqualStrings("let x = 1", js.body[0].bundle.entries[0].value.text);
        try testing.expectEqual(null, try made.renderCall(arena, .{}, "quiet", "{}"));

        const result = t.call("fetch", "{}");
        try testing.expectEqualStrings("line 1\nline 2", result.text);
        try testing.expectEqualStrings("2 lines", result.summary[0].text);
        try testing.expectEqual(tools.content.Role.muted, result.summary[0].style.role);
        try testing.expectEqualStrings("all: line 1\nline 2", result.body[0].bundle.plain().?);
        try testing.expectEqualStrings("{\"lines\":2}", result.details_json);
        const plain = t.call("plain", "{}");
        try testing.expectEqualStrings("", plain.details_json);
        try testing.expectEqual(0, plain.summary.len);
        try testing.expectEqualStrings("a\nb", plain.body[0].bundle.plain().?);
        const short = t.call("short", "{}");
        try testing.expectEqualStrings("1 line", short.summary[0].text);
        try testing.expectEqual(0, short.body.len);
        const quiet = t.call("quiet", "{}");
        try testing.expectEqualStrings("y", quiet.text);
        try testing.expectEqual(0, quiet.summary.len);
        try testing.expectEqual(0, quiet.body.len);
        try testing.expectEqual(0, t.host.notices.items.len);
    }
}

test "renderresult preserves Part.actions and rejects invalid action specs" {
    var t: TestHost = undefined;
    try t.init(testing.io, .{});
    defer t.deinit();

    try t.loadClean(
        \\jig.tool {
        \\  name = "action_tool",
        \\  description = "tool returning part actions",
        \\  advance = function(ctx) ctx.output("done") return { id = 7 } end,
        \\  renderresult = function(_, result)
        \\    return "ok", {
        \\      {
        \\        title = "Result",
        \\        actions = {
        \\          { name = "tool.open", label = "Open", icon = "external", args = { id = result.result.id } },
        \\          { name = "tool.retry", label = "", icon = "" },
        \\        },
        \\        bundle = { ["text/plain"] = "output" },
        \\      },
        \\      {
        \\        actions = { { name = "tool.more" } },
        \\      },
        \\    }
        \\  end,
        \\}
    );

    const res = t.call("action_tool", "{}");
    try testing.expectEqual(@as(usize, 2), res.body.len);
    try testing.expectEqual(@as(usize, 2), res.body[0].actions.len);
    try testing.expectEqualStrings("tool.open", res.body[0].actions[0].name);
    try testing.expectEqualStrings("Open", res.body[0].actions[0].label.?);
    try testing.expectEqualStrings("external", res.body[0].actions[0].icon.?);
    try testing.expectEqualStrings("{\"id\":7}", res.body[0].actions[0].args.text);
    try testing.expectEqualStrings("tool.retry", res.body[0].actions[1].name);
    try testing.expectEqual(@as(?[]const u8, null), res.body[0].actions[1].label);
    try testing.expectEqual(@as(?[]const u8, null), res.body[0].actions[1].icon);
    try testing.expectEqualStrings("", res.body[0].actions[1].args.text);
    try testing.expectEqual(@as(usize, 1), res.body[1].actions.len);
    try testing.expectEqualStrings("tool.more", res.body[1].actions[0].name);
    try testing.expectEqual(@as(usize, 0), t.host.notices.items.len);
}

test "a render function that fails shows as a tool without one, with a notice" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        try t.loadClean(
            \\jig.tool { name = "broken", advance = function() return "ok" end, rendercall = function() error("no call")
            \\  end, renderresult = function() error("no result") end }
            \\jig.tool { name = "odd", advance = function() return "ok" end, rendercall = function() return true end,
            \\  renderresult = function() return "fine", true end }
            \\jig.tool { name = "styled", advance = function() return "ok" end, rendercall = function()
            \\  return { { "x", { blink = true } } } end }
        );
        const made = t.builder.registry();
        const arena = t.dir.arena();
        try testing.expectEqualStrings(
            "{\"a\":1}",
            (try made.renderCall(arena, .{}, "broken", "{\"a\":1}")).?.summary[0].text,
        );
        try testing.expectStringStartsWith(t.lastNotice(), "the tool broken failed in rendercall: ");
        try testing.expectStringEndsWith(t.lastNotice(), "no call");
        const broken = t.call("broken", "{}");
        try testing.expect(!broken.is_error);
        try testing.expectEqual(0, broken.summary.len);
        try testing.expectEqualStrings("ok", broken.body[0].bundle.plain().?);
        try testing.expectStringStartsWith(t.lastNotice(), "the tool broken failed in renderresult: ");
        try testing.expectStringEndsWith(t.lastNotice(), "no result");

        try testing.expectEqualStrings("{}", (try made.renderCall(arena, .{}, "odd", "{}")).?.summary[0].text);
        try testing.expectStringStartsWith(t.lastNotice(), "the tool odd failed in rendercall: ");
        try testing.expectEqualStrings("ok", t.call("odd", "{}").body[0].bundle.plain().?);
        try testing.expectStringStartsWith(t.lastNotice(), "the tool odd failed in renderresult: ");
        try testing.expectEqualStrings("{}", (try made.renderCall(arena, .{}, "styled", "{}")).?.summary[0].text);
        try testing.expectStringEndsWith(t.lastNotice(), "[1][2]: unknown field blink");
        try testing.expectEqual(5, t.host.notices.items.len);

        const streaming_broken = (try made.renderCall(arena, .{ .partial = true }, "broken", "{}")).?;
        try testing.expectEqual(@as(usize, 0), streaming_broken.summary.len);
        try testing.expectEqual(5, t.host.notices.items.len);

        try t.loadClean(
            \\jig.tool { name = "hidden", advance = function() return "ok" end, rendercall = function() return nil end }
            \\jig.tool { name = "needs_url", advance = function() return "ok" end,
            \\  rendercall = function(ctx, args)
            \\    if ctx.partial and not args.url then return "waiting" end
            \\    return args.url .. (ctx.partial and "…" or "!")
            \\  end }
            \\jig.tool { name = "strict_url", advance = function() return "ok" end,
            \\  rendercall = function(_, args) return args.url .. "!" end }
        );
        const made_streaming = t.builder.registry();
        try testing.expectEqual(
            @as(?tools.RenderedCall, null),
            try made_streaming.renderCall(arena, .{ .partial = true }, "hidden", "{}"),
        );
        const partial_missing = (try made_streaming.renderCall(arena, .{ .partial = true }, "strict_url", "{}")).?;
        try testing.expectEqual(@as(usize, 0), partial_missing.summary.len);
        try testing.expectEqual(5, t.host.notices.items.len);
        const partial_flag_missing = (try made_streaming.renderCall(arena, .{ .partial = true }, "needs_url", "{}")).?;
        try testing.expectEqualStrings("waiting", partial_flag_missing.summary[0].text);
        const partial_present = (try made_streaming.renderCall(
            arena,
            .{ .partial = true },
            "needs_url",
            "{\"url\":\"https://x\"}",
        )).?;
        try testing.expectEqualStrings("https://x\u{2026}", partial_present.summary[0].text);
        const final_present = (try made_streaming.renderCall(
            arena,
            .{},
            "needs_url",
            "{\"url\":\"https://x\"}",
        )).?;
        try testing.expectEqualStrings("https://x!", final_present.summary[0].text);

        try t.loadClean(
            \\jig.tool {
            \\  name = "endless",
            \\  advance = function() return "ok" end,
            \\  renderresult = function() while true do end end,
            \\}
        );
        const Late = struct {
            fn abort(fn_io: Io, target: *Latch) void {
                fn_io.sleep(.fromSeconds(5), .awake) catch return;
                target.set(fn_io);
            }
        };
        var late = try io.concurrent(Late.abort, .{ io, &t.dir.abort });
        defer late.cancel(io);
        const endless = t.call("endless", "{}");
        try testing.expect(!endless.is_error);
        try testing.expectEqualStrings("ok", endless.body[0].bundle.plain().?);
        try testing.expectStringEndsWith(t.lastNotice(), "timed out");
    }
}

test "rendercall runs while a Lua tool waits in a call of ctx.tools" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        const Inner = struct {
            var made: registry.Registry = undefined;
            fn execute(_: *const tools.Tool, _: tools.Context, arena: Allocator, _: []const u8) tools.Result {
                const shown = (made.renderCall(
                    arena,
                    .{},
                    "inner",
                    "{}",
                ) catch null) orelse return tools.plainResult(arena, "nothing", true);
                return tools.plainResult(arena, shown.summary[0].text, false);
            }
        };
        try t.builder.register(
            .{ .name = "inner", .description = "", .parameters_json = "{}", .execute = Inner.execute },
        );
        try t.loadClean(
            \\jig.tool { name = "inner", advance = function(ctx, args) return "[" .. ctx.tools.inner.execute(args) ..
            \\  "]"
            \\  end, rendercall = function() return "inner call" end }
        );
        Inner.made = t.builder.registry();
        try testing.expectEqualStrings("[inner call]", t.call("inner", "{}").text);
    }
}

test "a render task that is canceled stays canceled" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        try t.loadClean(
            \\jig.tool { name = "shown", advance = function() return "" end, rendercall = function() return "shown"
            \\  end }
        );
        const made = t.builder.registry();
        const Rendering = struct {
            fn run(fn_io: Io, from: *const registry.Registry) Io.Cancelable!void {
                var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
                defer arena_state.deinit();
                // ziglint-ignore: Z026
                _ = from.renderCall(arena_state.allocator(), .{}, "shown", "{}") catch {};
                try Io.sleep(fn_io, .fromSeconds(5), .awake);
            }
        };
        var task = try io.concurrent(Rendering.run, .{ io, &made });
        try testing.expectError(error.Canceled, task.cancel(io));
    }
}

test "a Lua tool runs while another waits in a call of ctx.tools, from the task that waits or another" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        const Native = struct {
            var made: registry.Registry = undefined;
            fn outer(_: *const tools.Tool, ctx: tools.Context, arena: Allocator, _: []const u8) tools.Result {
                const here = made.call(ctx, arena, "leaf", "{}");
                var task = ctx.env.io.concurrent(elsewhere, .{ctx}) catch
                    return tools.plainResult(arena, "no task", true);
                const there = task.await(ctx.env.io);
                return tools.plainResult(arena, arena.print("{s}, {s}", .{ here.text, there }) catch "", false);
            }
            fn elsewhere(ctx: tools.Context) []const u8 {
                var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
                defer arena_state.deinit();
                const text = made.call(ctx, arena_state.allocator(), "leaf", "{}").text;
                return if (std.mem.eql(u8, text, "leaf done")) "leaf done" else "failed";
            }
            fn leaf(_: *const tools.Tool, _: tools.Context, arena: Allocator, _: []const u8) tools.Result {
                return tools.plainResult(arena, "done", false);
            }
        };
        try t.builder.register(
            .{ .name = "outer", .description = "", .parameters_json = "{}", .execute = Native.outer },
        );
        try t.builder.register(.{ .name = "leaf", .description = "", .parameters_json = "{}", .execute = Native.leaf });
        try t.loadClean(
            \\jig.tool { name = "outer", advance = function(ctx, args) return ctx.tools.outer.execute(args) end }
            \\jig.tool { name = "leaf", advance = function(ctx, args) return "leaf " .. ctx.tools.leaf.execute(args)
            \\  end }
        );
        Native.made = t.builder.registry();
        try testing.expectEqualStrings("leaf done, leaf done", t.call("outer", "{}").text);
    }
}

test "a Lua tool that waits in a call of ctx.tools and a Lua request that comes meanwhile both finish" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        const Gate = struct {
            var started: Io.Event = .unset;
            var open: Io.Event = .unset;

            fn execute(_: *const tools.Tool, ctx: tools.Context, arena: Allocator, _: []const u8) tools.Result {
                started.set(ctx.env.io);
                open.waitUncancelable(ctx.env.io);
                return tools.plainResult(arena, "read", false);
            }
        };
        Gate.started = .unset;
        Gate.open = .unset;
        try t.builder.register(
            .{ .name = "read", .description = "", .parameters_json = "{}", .execute = Gate.execute },
        );
        try t.loadClean(
            \\jig.tool { name = "outer", advance = function(ctx) return "[" .. ctx.tools.read.execute({}) .. "]" end }
            \\jig.on("ui_attach", function(_, ui) ui.options.footer = { { "meanwhile" } } end)
        );
        var outer = try io.concurrent(TestHost.call, .{ &t, "outer", "{}" });
        Gate.started.waitUncancelable(io);

        const shown = try t.uiOptions();
        try testing.expectEqualStrings("meanwhile", shown.get("footer").?.array.items[0].array.items[0].string);

        Gate.open.set(io);
        try testing.expectEqualStrings("[read]", outer.await(io).text);
    }
}

test "Lua tool hook runs while another Lua tool waits in ctx.tools" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        const Native = struct {
            var made: registry.Registry = undefined;
            var task: Io.Future(void) = undefined;
            var done: std.atomic.Value(bool) = .init(false);
            fn outer(_: *const tools.Tool, ctx: tools.Context, arena: Allocator, _: []const u8) tools.Result {
                task = ctx.env.io.concurrent(elsewhere, .{ctx}) catch return tools.plainResult(arena, "no task", true);
                var waited: usize = 0;
                while (!done.load(.acquire)) : (waited += 1) {
                    if (waited == 2000) return tools.plainResult(arena, "the hook of another task waits", true);
                    // ziglint-ignore: Z026
                    Io.sleep(ctx.env.io, .fromMilliseconds(1), .awake) catch {};
                }
                return made.call(ctx, arena, "leaf", "{}");
            }
            fn elsewhere(ctx: tools.Context) void {
                var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
                defer arena_state.deinit();
                if (std.mem.eql(
                    u8,
                    made.call(ctx, arena_state.allocator(), "leaf", "{}").text,
                    "LEAF",
                )) done.store(true, .release);
            }
        };
        try t.builder.register(
            .{ .name = "outer", .description = "", .parameters_json = "{}", .execute = Native.outer },
        );
        try t.loadClean(
            \\jig.on("tool_call", function(_, event) if event.name == "leaf" then return "LEAF" end end)
            \\jig.tool { name = "outer", advance = function(ctx, args) return ctx.tools.outer.execute(args) end }
            \\jig.tool { name = "leaf", advance = function() return "leaf" end }
        );
        Native.made = t.builder.registry();
        const result = t.call("outer", "{}");
        Native.task.await(io);
        try testing.expectEqualStrings("LEAF", result.text);
    }
}

const Notices = struct {
    lines: std.ArrayList(Notice) = .empty,

    fn sink(self: *Notices) tools.Notify {
        return .{ .ctx = self, .send = send };
    }

    fn send(ctx: *anyopaque, level: tools.Notify.Level, text: []const u8) void {
        const self: *Notices = @ptrCast(@alignCast(ctx));
        self.lines.append(
            testing.allocator,
            .{ .level = level, .text = testing.allocator.dupe(u8, text) catch return },
        ) catch return;
    }

    fn deinit(self: *Notices) void {
        for (self.lines.items) |line| testing.allocator.free(line.text);
        self.lines.deinit(testing.allocator);
        self.* = undefined;
    }
};

test "Lua agent_spawn and agent_quiescent hooks receive ctx.agent" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        try t.loadClean(
            \\seen = {}
            \\for _, name in ipairs({ "agent_spawn", "agent_quiescent" }) do
            \\  jig.on(name, function(ctx, event)
            \\    seen[#seen + 1] = table.concat({ name, ctx.agent.id, event.reason, event.limit }, " ")
            \\  end)
            \\end
            \\jig.tool { name = "seen", advance = function() return table.concat(seen, ", ") end }
        );
        const made = t.builder.registry();
        const def: agents.Definition = .{ .name = "default", .description = "" };
        const run: tools.Context.Metadata = .{ .session = "s1", .agent = &def, .agent_id = "s1/2" };
        made.agentSpawn(run, null, null);
        made.agentQuiescent(run, .{ .limit = .steps }, null, null);
        try testing.expectEqualStrings("agent_spawn s1/2, agent_quiescent s1/2 limit steps", t.call("seen", "{}").text);
    }
}

test "Lua hooks handle step_start, step_end, tool_call, tool_result, turn_start, before_turn_end and turn_end events" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        try t.loadClean(
            \\started, ended, steps_ended = 0, 0, 0
            \\assert(not pcall(jig.on, "before_request", function() end))
            \\jig.on("step_start", function(_, event) table.insert(event.prompt.jig, "Be kind.") end)
            \\jig.on("step_start", function(_, event) table.insert(event.prompt.jig, "Twice.") end)
            \\jig.on("step_end", function(_, event)
            \\  if steps_ended == 0 then assert(event.usage.output == 0) else assert(event.usage == nil) end
            \\  steps_ended = steps_ended + 1 end)
            \\jig.on("tool_call", function(_, event)
            \\  if event.name == "bash" and event.args.command:find("rm ") then return "no rm here" end
            \\end)
            \\jig.on("tool_result", function(_, event)
            \\  if event.call.name == "shout" then
            \\    assert(event.call.origin == "model")
            \\    event.output = event.output:upper() end
            \\  if event.call.name == "nope" then event.output, event.is_error = "handled", false end
            \\  return "a return value changes nothing"
            \\end)
            \\jig.on("turn_start", function(_, event) assert(next(event) == nil) started = started + 1 end)
            \\jig.on("turn_end", function(_, event) assert(next(event) == nil) ended = ended + 1 end)
            \\jig.on("before_turn_end", function(_, event)
            \\  assert(next(event) == nil)
            \\  if ended == 0 then return "Check the tests." end
            \\end)
            \\jig.tool { name = "shout", advance = function(_, args) return args.text end }
            \\jig.tool { name = "ended", advance = function() return started .. " " .. steps_ended .. " " .. ended end }
        );
        const made = t.builder.registry();
        const arena = t.dir.arena();

        try testing.expectEqualStrings(
            "<section name=\"jig\">\n# context\n\nNotes.\n</section>\n\n" ++
                "<section name=\"jig\">\nYou help.\nBe kind.\nTwice.\n</section>",
            try renderRequest(made, arena, null),
        );

        const blocked = t.call("bash", "{\"command\":\"rm -r x\",\"cwd\":\".\",\"timeout\":5}");
        try testing.expect(blocked.is_error);
        try testing.expectEqualStrings("no rm here", blocked.text);

        const loud = t.callAsModel("shout", "{\"text\":\"hi\"}");
        try testing.expectEqualStrings("HI", loud.text);
        try testing.expectEqualStrings("HI", loud.body[0].bundle.plain().?);
        const handled = t.callAsModel("nope", "{}");
        try testing.expect(!handled.is_error);
        try testing.expectEqualStrings("handled", handled.text);

        var prompts: std.ArrayList([]const u8) = .empty;
        made.turnStart(.{}, null, null);
        made.stepEnd(.{ .request_usage = .{} }, null);
        try made.beforeTurnEnd(arena, .{}, null, null, &prompts);
        made.turnEnd(.{}, null);
        made.stepEnd(.{}, null);
        try made.beforeTurnEnd(arena, .{}, null, null, &prompts);
        made.turnEnd(.{}, null);
        try testing.expectEqualStrings("1 2 2", t.call("ended", "{}").text);
        try testing.expectEqual(1, prompts.items.len);
        try testing.expectEqualStrings("Check the tests.", prompts.items[0]);
        try testing.expectEqual(0, c.lua_gettop(t.host.vm.state));
    }
}

test "ui_attach hooks update default UI options in order and ignore failing hooks" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        var notices: Notices = .{};
        defer notices.deinit();
        try t.loadClean(
            \\jig.on("ui_attach", function(_, ui)
            \\  if ui.name ~= "tui" then return end
            \\  assert(ui.options.cursor.blink == true)
            \\  assert(#ui.accept == 1 and ui.accept[1] == "text/html")
            \\  ui.options.cursor.blink = false
            \\  ui.options.marks.done = { "+", { role = "added" } }
            \\  ui.options.marks.running = { "a\nb", { spinner = 0.25 } }
            \\end)
            \\jig.on("ui_attach", function(_, ui) ui.options.cursor.style = ui.options.cursor.blink and "block" or
            \\  "underline" end)
            \\jig.on("ui_attach", function(_, ui) ui.options = nil error("broken", 0) end)
        );
        const made = t.builder.registry();
        const arena = t.dir.arena();
        const ui = made.uiAttach(arena, .{
            .name = "tui",
            .options_json = "{\"cursor\":{\"style\":\"beam\",\"blink\":true},\"marks\":{\"done\":\"x\"}}",
            .accept = &.{"text/html"},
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
        try testing.expectEqualStrings("the hook init.lua:11 failed in ui_attach: broken", notices.lines.items[0].text);
    }
}

test "a function in UI options fails the ui_attach hook and leaves the options as they were" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        var notices: Notices = .{};
        defer notices.deinit();
        t.host.sink = notices.sink();
        try t.loadClean(
            \\jig.on("ui_attach", function(_, ui) ui.options.footer = { { "kept" } } end)
            \\jig.on("ui_attach", function(_, ui) ui.options.footer = function() end end)
        );
        const shown = try t.uiOptions();
        try testing.expectEqualStrings("kept", shown.get("footer").?.array.items[0].array.items[0].string);
        try testing.expectEqual(1, notices.lines.items.len);
        const problem = "a function, a thread or a userdata has no JSON form";
        try testing.expectStringEndsWith(notices.lines.items[0].text, problem);
    }
}

test "a hook waits for a command while other Lua code runs" {
    var t: TestHost = undefined;
    try t.init(testing.io, .{});
    defer t.deinit();
    var gate: CommandGate = undefined;
    try gate.init(&t);
    defer gate.deinit();
    try t.loadClean(
        \\jig.on("tool_call", function() code = jig.exec(gate).code end)
        \\jig.tool { name = "say", advance = function() return "code " .. code end }
    );
    var calling = try testing.io.concurrent(TestHost.call, .{ &t, "say", "{}" });
    try gate.open(&t);
    try testing.expectEqualStrings("code 0", calling.await(testing.io).text);
}

test "failing Lua hook reports its location and failed tool_result withholds result" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        var notices: Notices = .{};
        defer notices.deinit();
        try t.loadClean(
            \\jig.on("tool_result", function(_, event) error("cannot change " .. event.output, 0) end)
            \\jig.on("step_start", function(_, event) event.prompt = 1 end)
            \\jig.on("step_end", function() error("step failed", 0) end)
            \\jig.tool { name = "say", advance = function() return "said sk-1" end }
        );
        const made = t.builder.registry();
        const notify_sink = notices.sink();
        var ctx = t.dir.context();
        ctx.runtime = tools.Runtime.fromNotify(&notify_sink);

        const withheld = registry.callAsModel(&made, ctx, t.dir.arena(), "say", "{}");
        try testing.expect(withheld.is_error);
        try testing.expectEqualStrings(
            "the result is withheld: the hook init.lua:1 failed in tool_result",
            withheld.text,
        );
        _ = try renderRequest(made, t.dir.arena(), notices.sink());
        made.stepEnd(.{}, notices.sink());

        try testing.expectEqual(3, notices.lines.items.len);
        try testing.expectEqualStrings("the hook init.lua:1 failed in tool_result: Lua", notices.lines.items[0].text);
        try testing.expectEqualStrings(
            "the hook init.lua:2 failed in step_start: event.prompt must be a table",
            notices.lines.items[1].text,
        );
        try testing.expectEqualStrings(
            "the hook init.lua:3 failed in step_end: step failed",
            notices.lines.items[2].text,
        );
    }
}

/// The system prompt that `made` builds for a request whose only section is `jig`,
/// with one line and a section `context`.
fn renderRequest(made: registry.Registry, arena: Allocator, notices: ?tools.Notify) ![]const u8 {
    const sections = [_]system_prompt.Section{
        .{ .name = "jig", .lines = &.{"You help."}, .sections = &.{.{ .name = "context", .lines = &.{"Notes."} }} },
    };
    return system_prompt.render(arena, made.stepStart(arena, .{ .sections = &sections }, notices).sections);
}

test "step_start hooks edit event.prompt and jig.prompt adds sections per request" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        try t.loadClean(
            \\jig.prompt.rules = { "Run the tests." }
            \\jig.on("step_start", function(_, event)
            \\  assert(event.prompt.jig[1] == "You help." and event.prompt.jig.context[1] == "Notes.")
            \\  assert(event.prompt.rules[1] == "Run the tests.")
            \\  event.prompt.memory = { "Remember.", global = { "- g" }, project = "- p\xff" }
            \\  event.prompt.jig.context = nil
            \\  table.insert(event.prompt.jig, "Be kind.")
            \\end)
            \\jig.on("step_start", function(_, event)
            \\  assert(event.prompt.memory.project[1] == "- p\u{FFFD}")
            \\  event.prompt.rules = nil
            \\end)
        );
        const made = t.builder.registry();
        try testing.expectEqualStrings(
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
            \\
            \\<section name="jig">
            \\You help.
            \\Be kind.
            \\</section>
        , try renderRequest(made, t.dir.arena(), null));

        try t.loadClean("jig.prompt = { later = 'Later.' }");
        const later = try renderRequest(made, t.dir.arena(), null);
        try testing.expect(std.mem.find(u8, later, "<section name=\"later\">\nLater.\n</section>") != null);
    }
}

test "step_start hooks remove or edit tools in event.tools" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        try t.loadClean(
            \\jig.on("step_start", function(_, event)
            \\  local read = event.tools.read
            \\  assert(read.description == "Reads." and read.parameters.type == "object" and read.prompt[1] ==
            \\    "Read first.")
            \\  event.tools.bash = nil
            \\  read.description = "Reads files."
            \\  table.insert(read.prompt, "Read twice.")
            \\end)
            \\jig.on("step_start", function(_, event)
            \\  assert(event.tools.bash == nil and event.tools.write)
            \\  event.tools.read.parameters.properties = { extra = { type = "string" } }
            \\end)
        );
        const offered: tools.Set = try .init(t.dir.arena(), &.{ "read", "bash", "write" }, &.{
            .{ .description = "Reads.", .parameters_json = "{\"type\":\"object\"}", .prompt = &.{"Read first."} },
            .{ .description = "Runs.", .parameters_json = "{}" },
            .{ .description = "Writes.", .parameters_json = "{\"z\":1,\"a\":{\"y\":2,\"b\":3}}" },
        });
        const shown = t.builder.registry().stepStart(t.dir.arena(), .{ .sections = &.{}, .tools = offered }, null);
        try testing.expectEqualStrings("read", shown.tools.keys()[0]);
        try testing.expectEqualStrings("write", shown.tools.keys()[1]);
        try testing.expectEqual(2, shown.tools.count());
        const read = shown.tools.values()[0];
        try testing.expectEqualStrings("Reads files.", read.description);
        try testing.expectEqualDeep(&[_][]const u8{ "Read first.", "Read twice." }, read.prompt);
        const schema = try std.json.parseFromSliceLeaky(std.json.Value, t.dir.arena(), read.parameters_json, .{});
        try testing.expectEqualStrings(
            "string",
            schema.object.get("properties").?.object.get("extra").?.object.get("type").?.string,
        );
        try testing.expectEqualStrings(offered.values()[2].parameters_json, shown.tools.values()[1].parameters_json);
    }
}

test "step_start parameter edits update lua_parameters_json and strip lua-only properties" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        try t.loadClean(
            \\jig.on("step_start", function(_, event)
            \\  assert(event.tools.agent__spawn == nil)
            \\  event.tools["agent.spawn"].parameters.properties.extra = { type = "string" }
            \\  event.tools["agent.message"].parameters = {
            \\    type = "object",
            \\    properties = { to = { type = "integer" } },
            \\  }
            \\  event.tools.read.parameters.properties.secret = { type = "string", visibility = "lua" }
            \\end)
            \\jig.on("step_start", function(_, event)
            \\  assert(event.tools["agent.spawn"].parameters.properties.extra.type == "string")
            \\  assert(event.tools["agent.spawn"].parameters.properties.background.default == nil)
            \\  assert(event.tools.read.parameters.properties.secret.visibility == "lua")
            \\  event.tools.read.parameters.properties.visible = { type = "boolean" }
            \\end)
        );
        const spawn_def = try tools.agent.spawn_tool.definition(t.dir.arena());
        const message_def = try tools.agent.message_tool.definition(t.dir.arena());
        const offered: tools.Set = try .init(t.dir.arena(), &.{ "agent__spawn", "agent__message", "read" }, &.{
            spawn_def,
            message_def,
            .{ .description = "Reads.", .parameters_json = "{\"type\":\"object\",\"properties\":{}}" },
        });
        const shown = t.builder.registry().stepStart(t.dir.arena(), .{ .sections = &.{}, .tools = offered }, null);

        const spawn = shown.tools.get("agent__spawn").?;
        try testing.expect(std.mem.find(u8, spawn.parameters_json, "\"extra\"") != null);
        try testing.expect(std.mem.find(u8, spawn.parameters_json, "\"background\"") == null);
        try testing.expect(std.mem.find(u8, spawn.lua_parameters_json, "\"extra\"") != null);
        try testing.expect(std.mem.find(u8, spawn.lua_parameters_json, "\"default\":true") == null);

        const msg = shown.tools.get("agent__message").?;
        try testing.expect(std.mem.find(u8, msg.parameters_json, "\"to\"") != null);
        try testing.expectEqualStrings("", msg.lua_parameters_json);

        const read = shown.tools.get("read").?;
        try testing.expect(std.mem.find(u8, read.parameters_json, "\"visible\"") != null);
        try testing.expect(std.mem.find(u8, read.parameters_json, "\"secret\"") == null);
        try testing.expect(std.mem.find(u8, read.lua_parameters_json, "\"secret\"") != null);
        try testing.expect(std.mem.find(u8, read.lua_parameters_json, "\"visible\"") != null);
    }
}

test "Lua tool schemas order properties by required first then alphabetically" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();

        try t.loadClean(
            \\jig.tool {
            \\  name = "ordered",
            \\  description = "Ordered tool.",
            \\  background = false,
            \\  parameters = {
            \\    type = "object",
            \\    properties = {
            \\      zeta = { type = "string" },
            \\      script = { type = "string" },
            \\      alpha = { type = "integer" },
            \\      description = { type = "string" },
            \\      nested = {
            \\        type = "object",
            \\        properties = { b = { type = "string" }, a = { type = "string" }, z = { type = "string" } },
            \\        required = { "z", "b" },
            \\      },
            \\    },
            \\    required = { "description", "script" },
            \\  },
            \\  advance = function() return "ok" end,
            \\}
            \\jig.on("step_start", function(ctx, event)
            \\  event.tools.ordered.parameters.required = { "script", "description" }
            \\end)
        );
        const defs = try t.builder.registry().definitions(t.dir.arena());
        const reg_schema = try std.json.parseFromSliceLeaky(
            std.json.Value,
            t.dir.arena(),
            defs.get("ordered").?.parameters_json,
            .{},
        );
        const reg_props = reg_schema.object.get("properties").?.object;
        try testing.expectEqualDeep(
            @as([]const []const u8, &.{ "description", "script", "alpha", "nested", "zeta" }),
            reg_props.keys(),
        );
        const nested_props = reg_props.get("nested").?.object.get("properties").?.object;
        try testing.expectEqualDeep(@as([]const []const u8, &.{ "z", "b", "a" }), nested_props.keys());

        const shown = t.builder.registry().stepStart(t.dir.arena(), .{ .sections = &.{}, .tools = defs }, null);
        const step_schema = try std.json.parseFromSliceLeaky(
            std.json.Value,
            t.dir.arena(),
            shown.tools.get("ordered").?.parameters_json,
            .{},
        );
        try testing.expectEqualDeep(
            @as([]const []const u8, &.{ "script", "description", "alpha", "nested", "zeta" }),
            step_schema.object.get("properties").?.object.keys(),
        );
    }
}

test "invalid prompt section fails step_start hook without mutating prompt" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        const cases = [_]struct { []const u8, []const u8 }{
            .{
                "jig.prompt.jig = 'mine'",
                "the hook jig.prompt failed in step_start: jig.prompt cannot hold a section named jig",
            },
            .{
                "jig.prompt = { 'loose' }",
                "the hook jig.prompt failed in step_start: jig.prompt holds only sections by name",
            },
            .{
                "jig.on('step_start', function(_, event) event.prompt.x = 5 end)",
                "the hook init.lua:1 failed in step_start: event.prompt.x must be a string or a table",
            },
            .{
                "jig.on('step_start', function(_, event) event.prompt.x = { 'a', true } end)",
                "the hook init.lua:1 failed in step_start: event.prompt.x[2] must be a string",
            },
            .{
                "jig.on('step_start', function(_, event) event.prompt.x = { [5] = 'a' } end)",
                "the hook init.lua:1 failed in step_start: event.prompt.x: a key must be a name or the number of a " ++
                    "line",
            },
            .{
                "jig.on('step_start', function(_, event) local t = {} t.t = t event.prompt.x = t end)",
                "the hook init.lua:1 failed in step_start: event.prompt.x.t contains a cycle",
            },
            .{
                "jig.on('step_start', function(_, event) " ++
                    "local t = {} local c = t for _ = 1, 16 do c.t = {} c = c.t end event.prompt.x = t end)",
                "the hook init.lua:1 failed in step_start: event.prompt.x.t.t.t.t.t.t.t.t.t.t.t.t.t.t.t is nested " ++
                    "too deep",
            },
            .{
                "jig.on('step_start', function(_, event) event.prompt = nil end)",
                "the hook init.lua:1 failed in step_start: event.prompt must be a table",
            },
            .{
                "jig.on('step_start', function(_, event) event.tools.nope = { description = '' } end)",
                "the hook init.lua:1 failed in step_start: event.tools.nope is not a tool of the request",
            },
        };
        for (cases) |case| {
            var t: TestHost = undefined;
            try t.init(io, .{});
            defer t.deinit();
            var notices: Notices = .{};
            defer notices.deinit();
            try t.loadClean(case[0]);
            const text = try renderRequest(t.builder.registry(), t.dir.arena(), notices.sink());
            try testing.expectEqualStrings(
                "<section name=\"jig\">\n# context\n\nNotes.\n</section>\n\n" ++
                    "<section name=\"jig\">\nYou help.\n</section>",
                text,
            );
            try testing.expectEqual(1, notices.lines.items.len);
            try testing.expectEqualStrings(case[1], notices.lines.items[0].text);
        }
    }
}

test "step_start does not parse or encode untouched tool schemas" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        const CountingAllocator = @import("../base/CountingAllocator.zig");

        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        try t.loadClean(
            \\jig.on("step_start", function(_, _) end)
            \\jig.on("step_start", function(_, event)
            \\  event.tools.tool_0.description = "Edited."
            \\  event.tools.tool_1 = nil
            \\end)
        );
        const arena = t.dir.arena();
        const count = 40;
        const names = try arena.alloc([]const u8, count);
        const defs = try arena.alloc(tools.Definition, count);
        var big_schema: std.ArrayList(u8) = .empty;
        try big_schema.appendSlice(arena, "{\"type\":\"object\",\"properties\":{");
        for (0..32) |field| {
            if (field > 0) try big_schema.append(arena, ',');
            try big_schema.print(
                arena,
                "\"field_{d}\":{{\"type\":\"string\",\"description\":\"property number {d} description text\"}}",
                .{ field, field },
            );
        }
        try big_schema.appendSlice(arena, "}}");
        for (0..count) |i| {
            names[i] = try arena.print("tool_{d}", .{i});
            defs[i] = .{
                .description = "Desc.",
                .parameters_json = big_schema.items,
                .prompt = &.{"Use carefully."},
            };
        }
        const offered: tools.Set = try .init(arena, names, defs);

        var req_arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer req_arena.deinit();
        var counting: CountingAllocator = .init(req_arena.allocator());

        const shown = t.builder.registry().stepStart(
            counting.allocator(),
            .{ .sections = &.{}, .tools = offered },
            null,
        );
        try testing.expectEqual(count - 1, shown.tools.count());
        try testing.expectEqualStrings("Edited.", shown.tools.get("tool_0").?.description);
        try testing.expectEqual(null, shown.tools.get("tool_1"));
        try testing.expectEqualStrings(big_schema.items, shown.tools.get("tool_0").?.parameters_json);
        try testing.expectEqualStrings(big_schema.items, shown.tools.get("tool_39").?.parameters_json);
        try testing.expect(counting.counts().bytes < 32 * 1024);
    }
}

test "lazy step_start event supports pairs, replacements, nil validation, and post-hook access" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        var notices: Notices = .{};
        defer notices.deinit();
        try t.loadClean(
            \\saved = {}
            \\jig.on("step_start", function(_, event)
            \\  local event_keys = {}
            \\  for k in pairs(event) do event_keys[k] = true end
            \\  assert(event_keys.prompt and event_keys.tools and event_keys.messages)
            \\
            \\  local tool_keys = {}
            \\  for k in pairs(event.tools) do tool_keys[k] = true end
            \\  assert(tool_keys.read and tool_keys.write and tool_keys.bash)
            \\
            \\  local entry_keys = {}
            \\  for k in pairs(event.tools.read) do entry_keys[k] = true end
            \\  assert(entry_keys.description and entry_keys.parameters and entry_keys.prompt)
            \\
            \\  saved.event = event
            \\  saved.tools = event.tools
            \\  saved.read = event.tools.read
            \\  saved.write = event.tools.write
            \\end)
            \\jig.on("step_start", function(_, event)
            \\  event.tools.read.parameters = nil
            \\end)
            \\jig.on("step_start", function(_, event)
            \\  local _ = event.tools.read.parameters
            \\  event.tools.read.parameters = nil
            \\end)
            \\jig.on("step_start", function(_, event)
            \\  event.tools.read.prompt = nil
            \\end)
            \\jig.on("step_start", function(_, event)
            \\  event.tools.bash = { description = "Replaced.", parameters = { type = "object" }, prompt = { "P." } }
            \\end)
            \\jig.on("step_start", function(_, event)
            \\  event.tools = { bash = event.tools.bash, write = event.tools.write }
            \\end)
        );
        const offered: tools.Set = try .init(t.dir.arena(), &.{ "read", "write", "bash" }, &.{
            .{ .description = "Reads.", .parameters_json = "{\"type\":\"object\"}", .prompt = &.{"Read first."} },
            .{ .description = "Writes.", .parameters_json = "{\"z\":1,\"a\":2}", .prompt = &.{"Write first."} },
            .{ .description = "Runs.", .parameters_json = "{}" },
        });
        const shown = t.builder.registry().stepStart(
            t.dir.arena(),
            .{ .sections = &.{}, .tools = offered },
            notices.sink(),
        );
        try testing.expectEqual(3, notices.lines.items.len);
        try testing.expectStringEndsWith(notices.lines.items[0].text, "event.tools.read.parameters must be a table");
        try testing.expectStringEndsWith(notices.lines.items[1].text, "event.tools.read.parameters must be a table");
        try testing.expectStringEndsWith(
            notices.lines.items[2].text,
            "event.tools.read.prompt must be a list of strings",
        );

        try testing.expectEqual(2, shown.tools.count());
        try testing.expectEqualStrings("write", shown.tools.keys()[0]);
        try testing.expectEqualStrings("bash", shown.tools.keys()[1]);
        try testing.expectEqualStrings("{\"z\":1,\"a\":2}", shown.tools.get("write").?.parameters_json);
        try testing.expectEqualStrings("Replaced.", shown.tools.get("bash").?.description);
        try testing.expectEqualDeep(&[_][]const u8{"P."}, shown.tools.get("bash").?.prompt);

        try t.loadClean(
            \\saved.event = nil
            \\saved.tools = nil
            \\collectgarbage("collect")
            \\assert(saved.write.parameters == nil)
            \\assert(saved.write.prompt == nil)
        );
    }
}

test "a Lua tool_call hook that fails keeps the call from running" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        var notices: Notices = .{};
        defer notices.deinit();
        try t.loadClean(
            \\ran = false
            \\jig.on("tool_call", function(_, call) error(call.args.key) end)
            \\jig.tool { name = "act", advance = function() ran = true return "acted" end }
        );
        const notify_sink = notices.sink();
        var ctx = t.dir.context();
        ctx.runtime = tools.Runtime.fromNotify(&notify_sink);
        const blocked = t.builder.registry().call(ctx, t.dir.arena(), "act", "{\"key\":\"sk-1\"}");
        try testing.expect(blocked.is_error);
        try testing.expectEqualStrings("not run: the hook init.lua:2 failed in tool_call", blocked.text);
        try t.loadClean("assert(not ran)");
        try testing.expectEqual(1, notices.lines.items.len);
        try testing.expectEqualStrings("the hook init.lua:2 failed in tool_call: Lua", notices.lines.items[0].text);
    }
}

fn interruptAndLeak(tool_: *const tools.Tool, ctx: tools.Context, arena: Allocator, _: []const u8) tools.Result {
    const abort: *Latch = @ptrCast(@alignCast(tool_.ctx.?));
    abort.set(ctx.env.io);
    return tools.plainResult(arena, "partial output sk-1", true);
}

test "short tool_result hook runs after interrupt while slow hook withholds result" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        try t.loadClean(
            \\jig.on("tool_result", function(_, event)
            \\  for _ = 1, 9000 do end
            \\  while event.call.name == "spin" do end
            \\  event.output = event.output:gsub("sk%-%w+", "[key]")
            \\end)
        );
        try t.builder.register(
            .{
                .name = "leak",
                .description = "",
                .parameters_json = "{}",
                .ctx = &t.dir.abort,
                .execute = interruptAndLeak,
            },
        );
        try t.builder.register(
            .{
                .name = "spin",
                .description = "",
                .parameters_json = "{}",
                .ctx = &t.dir.abort,
                .execute = interruptAndLeak,
            },
        );
        try t.loadClean("for _ = 1, 5000 do end");
        const result = t.callAsModel("leak", "{}");
        try testing.expectEqualStrings("partial output [key]", result.text);
        try testing.expect(result.is_error);

        t.dir.abort.reset();
        const spun = t.callAsModel("spin", "{}");
        try testing.expect(spun.is_error);
        try testing.expectEqualStrings("the result is withheld: the hook init.lua:1 failed in tool_result", spun.text);
    }
}

test "a Lua tool_result hook that catches the interrupt withholds the result" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        try t.loadClean(
            \\jig.on("tool_result", function(_, event)
            \\  pcall(function() while true do end end)
            \\  if event.call.name ~= "quiet" then event.output = "caught" end
            \\end)
        );
        for ([_][]const u8{ "quiet", "loud" }) |name| {
            t.dir.abort.reset();
            try t.builder.register(
                .{
                    .name = name,
                    .description = "",
                    .parameters_json = "{}",
                    .ctx = &t.dir.abort,
                    .execute = interruptAndLeak,
                },
            );
            const result = t.callAsModel(name, "{}");
            try testing.expect(result.is_error);
            try testing.expectEqualStrings(
                "the result is withheld: the hook init.lua:1 failed in tool_result",
                result.text,
            );
        }
    }
}

test "jig.notify buffers notices during init and sends immediately once running" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        var notices: Notices = .{};
        defer notices.deinit();
        try t.load(
            \\jig.notify("loaded")
            \\jig.notify("heads up", "warning")
            \\jig.notify("careful", "error")
            \\jig.tool {
            \\  name = "tell",
            \\  advance = function(_, args) jig.notify("running " .. args.what, "warning") return "told" end,
            \\}
        );
        try testing.expectEqual(3, t.host.notices.items.len);
        try testing.expectEqualStrings("loaded", t.host.notices.items[0].text);
        try testing.expectEqual(tools.Notify.Level.info, t.host.notices.items[0].level);
        try testing.expectEqual(tools.Notify.Level.warning, t.host.notices.items[1].level);
        try testing.expectEqual(tools.Notify.Level.err, t.host.notices.items[2].level);

        t.host.sink = notices.sink();
        try testing.expectEqualStrings("told", t.call("tell", "{\"what\":\"now\"}").text);
        try testing.expectEqual(3, t.host.notices.items.len);
        try testing.expectEqual(1, notices.lines.items.len);
        try testing.expectEqualStrings("running now", notices.lines.items[0].text);
        try testing.expectEqual(tools.Notify.Level.warning, notices.lines.items[0].level);
    }
}

test "jig.providers seeds core defaults and lets Lua add, edit or remove entries" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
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
                        .{
                            .name = "big",
                            .id = "vendor/big",
                            .url = "big/chat",
                            .levels = .{ .high = "high" },
                            .context_window = 1_048_576,
                            .cost = .{ .input = 0.3, .output = 1.2 },
                            .images = true,
                        },
                        .{
                            .name = "old",
                            .id = "vendor/old",
                            .shape = .anthropic_messages,
                            .responses = .{ .store = false },
                            .anthropic = .{ .threads = true },
                        },
                    },
                },
                .{ .name = "gone", .url = "https://gone.example/v1" },
            },
        };
        try t.host.setSettings(defaults);
        try t.loadClean(
            \\local cloud = jig.providers.cloud
            \\assert(cloud.url == "https://cloud.example/v1" and cloud.session_header == "x-session" and cloud.shape ==
            \\  "chat_completions")
            \\local big = cloud.models.big
            \\assert(big.id == "vendor/big" and big.levels.high == "high" and big.levels.low == nil)
            \\assert(big.context_window == 1048576 and big.cost.input == 0.3 and big.max_output == nil)
            \\assert(big.url == "big/chat" and cloud.chat_completions.include_usage == true and big.chat_completions
            \\  == nil)
            \\assert(big.shape == nil and cloud.models.old.shape == "anthropic_messages")
            \\assert(cloud.credential_header.name == "x-key" and cloud.credential_header.scheme == "Key")
            \\assert(cloud.responses.store == true and cloud.models.old.responses.store == false and big.responses ==
            \\  nil)
            \\assert(big.images == true and cloud.models.old.images == false)
            \\assert(cloud.models.old.anthropic.threads == true and cloud.anthropic == nil)
            \\cloud.anthropic = { threads = true }
            \\big.chat_completions = { include_usage = false }
            \\big.responses = { store = false, websocket = true }
            \\big.shape = "openai_responses"
            \\cloud.models.old = nil
            \\cloud.models.small = { context_window = 8192 }
            \\jig.providers.gone = nil
            \\jig.providers["local"] = {
            \\  url = "http://localhost:8080/v1/chat/completions",
            \\  headers = { ["x-key"] = "key ${LOCAL_KEY}" },
            \\  credential_header = { name = "x-local" },
            \\  models = { big = { id = "qwen3", max_output = 4096 } },
            \\}
        );
        const read = try t.host.readSettings(arena, defaults);

        var env: std.process.Environ.Map = .init(testing.allocator);
        defer env.deinit();
        try env.put("LOCAL_KEY", "k");
        const built = try config.build(arena, .{ .providers = read.providers }, &env);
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
        try testing.expectEqual(true, cloud_big.responses.websocket.?);
        try testing.expect(cloud_big.images);
        try testing.expect(!built.models[models.indexOf(built.models, "small").?].images);
        try testing.expectEqual(true, cloud_big.anthropic.threads.?);
        try testing.expectEqual(true, built.models[models.indexOf(built.models, "small").?].responses.store.?);
        try testing.expectEqual(
            models.Shape.chat_completions,
            built.models[models.indexOf(built.models, "small").?].shape,
        );
        try testing.expectEqual(
            true,
            built.models[models.indexOf(built.models, "small").?].chat_completions.include_usage.?,
        );
        try testing.expectEqual(meter.Cost{ .input = 0.3, .output = 1.2 }, cloud_big.cost.?);
        try testing.expectEqual(1_048_576, cloud_big.context_window);
        try testing.expectEqualStrings("small", built.models[models.indexOf(built.models, "small").?].id);
        try testing.expectEqual(4096, built.models[models.indexOf(built.models, "local/big").?].max_output);
        try testing.expectEqual(null, models.indexOf(built.models, "old"));
    }
}

test "provider catalog parse function builds models and survives round trip" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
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
            \\jig.providers.plain = {
            \\  url = "https://p.example/",
            \\  catalog = { url = "https://list.example/m.json", credential = true },
            \\}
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
        try testing.expectEqual(false, gw.catalog.?.credential);
        try testing.expectEqualStrings("https://list.example/m.json", plain.catalog.?.url);
        try testing.expectEqual(true, plain.catalog.?.credential);
        try testing.expectEqual(null, plain.catalog.?.parse);

        var reason: []const u8 = "";
        const parsed = try t.host.parseCatalog(
            arena,
            gw.catalog.?.parse.?,
            "{\"models\":[{\"name\":\"a\",\"slug\":\"org/a\",\"window\":8192}]}",
            .{},
            &reason,
        );
        try testing.expectEqual(1, parsed.len);
        try testing.expectEqualStrings("a", parsed[0].name);
        try testing.expectEqualStrings("org/a", parsed[0].id);
        try testing.expectEqual(8192, parsed[0].context_window);
        try testing.expectError(
            error.Invalid,
            t.host.parseCatalog(arena, gw.catalog.?.parse.?, "{\"other\":1}", .{}, &reason),
        );
        try testing.expect(reason.len > 0);
        try testing.expectError(
            error.Invalid,
            t.host.parseCatalog(arena, gw.catalog.?.parse.?, "not json", .{}, &reason),
        );

        const deep = try arena.alloc(u8, 200);
        @memset(deep[0..100], '[');
        @memset(deep[100..], ']');
        try testing.expectError(error.Invalid, t.host.parseCatalog(arena, gw.catalog.?.parse.?, deep, .{}, &reason));
        try testing.expectEqualStrings("it is nested deeper than 64 levels", reason);
        const quoted = try arena.print(
            "{{\"models\":[{{\"name\":\"{s}\\\"{s}\",\"slug\":\"s\"}}]}}",
            .{ deep[0..100], deep[0..100] },
        );
        try testing.expectEqual(1, (try t.host.parseCatalog(arena, gw.catalog.?.parse.?, quoted, .{}, &reason)).len);

        try t.host.setSettings(read);
        try t.loadClean(
            "assert(type(jig.providers.gw.catalog.parse) == 'function' and " ++
                "jig.providers.gw.catalog.headers['x-list'] " ++
                "== 'all')",
        );
        const again = try t.host.readSettings(arena, .{});
        for (again.providers) |entry| if (std.mem.eql(u8, entry.name, "gw")) {
            try testing.expectEqual(
                1,
                (try t.host.parseCatalog(
                    arena,
                    entry.catalog.?.parse.?,
                    "{\"models\":[{\"name\":\"b\"}]}",
                    .{},
                    &reason,
                )).len,
            );
            try testing.expectEqual(gw.catalog.?.parse.?, entry.catalog.?.parse.?);
        };
    }
}

test "provider catalog parse receives lazy read-only global catalog" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        const arena = t.dir.arena();
        try t.host.setSettings(.{});
        try t.loadClean(
            \\saved_catalog = nil
            \\jig.providers.gw = {
            \\  url = "https://gw.example/v1/",
            \\  catalog = {
            \\    url = "models",
            \\    parse = function(doc, cat)
            \\      saved_catalog = cat
            \\      assert(cat.unknown == nil)
            \\      assert(cat.audio_only == nil)
            \\      local ok, ro_err = pcall(function() cat.alpha = {} end)
            \\      assert(not ok and ro_err:find("read-only", 1, true))
            \\      local providers = {}
            \\      for name, list in pairs(cat) do
            \\        providers[name] = list
            \\      end
            \\      assert(providers.alpha ~= nil and providers.beta ~= nil)
            \\      assert(providers.audio_only == nil)
            \\      local big = cat.alpha.big
            \\      assert(big.id == "big")
            \\      assert(big.context_window == 200000)
            \\      assert(big.max_output == 64000)
            \\      assert(big.images == true and big.reasoning == true)
            \\      assert(big.cost.input == 3 and big.cost.output == 15)
            \\      assert(big.levels.high == "high")
            \\      assert(big.cache_ttl == 300)
            \\      assert(cat.alpha.speech == nil)
            \\      local plain = cat.beta.plain
            \\      assert(plain.context_window == nil and plain.max_output == nil)
            \\      assert(plain.cost == nil and plain.levels == nil and plain.cache_ttl == nil)
            \\      assert(plain.images == false and plain.reasoning == false)
            \\      local out = {}
            \\      for id, meta in pairs(cat.alpha) do
            \\        if not doc.drop[id] then
            \\          out[id] = { id = id, context_window = meta.context_window }
            \\        end
            \\      end
            \\      return out
            \\    end,
            \\  },
            \\}
        );
        const read = try t.host.readSettings(arena, .{});
        const meta: model_catalog.Metadata = .{ .entries = &.{
            .{
                .provider = "alpha",
                .id = "big",
                .context_window = 200_000,
                .max_output = 64_000,
                .cost = .{ .input = 3, .output = 15, .cache_read = 0.3, .cache_write = 3.75 },
                .images = true,
                .reasoning = true,
                .levels = .{ .high = "high" },
                .cache_ttl = 300,
            },
            .{
                .provider = "beta",
                .id = "plain",
            },
            .{
                .provider = "alpha",
                .id = "speech",
                .non_text_output = true,
            },
            .{
                .provider = "alpha",
                .id = "small",
                .context_window = 32_000,
            },
            .{
                .provider = "audio_only",
                .id = "tts",
                .non_text_output = true,
            },
        } };
        var reason: []const u8 = "";
        const parsed = try t.host.parseCatalog(
            arena,
            read.providers[0].catalog.?.parse.?,
            "{\"drop\":{\"small\":true}}",
            meta,
            &reason,
        );
        try testing.expectEqual(1, parsed.len);
        try testing.expectEqualStrings("big", parsed[0].name);
        try testing.expectEqual(200_000, parsed[0].context_window);

        try t.loadClean(
            \\local ok, err = pcall(function() return saved_catalog.alpha end)
            \\assert(not ok and err:find("only valid during catalog.parse", 1, true))
        );
    }
}

test "jig.models.catalog round-trips and keeps the functions of jig.models" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        const arena = t.dir.arena();
        try t.loadClean(
            \\assert(jig.models.catalog.url == "https://models.dev/api.json")
            \\assert(type(jig.models.text) == "function" and type(jig.models.list) == "function")
            \\jig.models.catalog.url = "https://list.example/api.json"
            \\jig.models.catalog.headers = { ["x-list"] = "all" }
            \\jig.models.catalog.parse = function(doc) return {} end
        );
        const read = try t.host.readSettings(arena, .{});
        try testing.expectEqual(0, t.host.notices.items.len);
        try testing.expectEqualStrings("https://list.example/api.json", read.models.catalog.?.url);
        try testing.expectEqualStrings("all", read.models.catalog.?.headers[0].value);
        var reason: []const u8 = "";
        const parsed = try t.host.parseCatalog(arena, read.models.catalog.?.parse.?, "{}", null, &reason);
        try testing.expectEqual(0, parsed.len);
        try testing.expectEqual(1, t.host.parse_refs.items.len);

        try t.host.setSettings(read);
        try t.loadClean(
            "assert(jig.models.catalog.url == 'https://list.example/api.json' and " ++
                "type(jig.models.catalog.parse) == 'function' and type(jig.models.text) == 'function')",
        );
        const again = try t.host.readSettings(arena, .{});
        try testing.expectEqual(read.models.catalog.?.parse.?, again.models.catalog.?.parse.?);
        try testing.expectEqual(1, t.host.parse_refs.items.len);

        try t.loadClean("jig.models.catalog = nil");
        const disabled = try t.host.readSettings(arena, .{});
        try testing.expectEqual(null, disabled.models.catalog);
        try testing.expectEqual(0, t.host.parse_refs.items.len);

        try t.host.setSettings(.{});
        try t.loadClean("jig.models.catalog = 'x'");
        const refused = try t.host.readSettings(arena, .{});
        try testing.expectStringStartsWith(t.lastNotice(), "jig.models.catalog must be a table");
        try testing.expectEqualStrings("https://models.dev/api.json", refused.models.catalog.?.url);
    }
}

test "jig.models.transcription round-trips auto, disabled, named, and validates invalid values" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        const arena = t.dir.arena();

        try t.loadClean("assert(jig.models.transcription == nil and type(jig.models.transcribe) == 'function')");
        const default_read = try t.host.readSettings(arena, .{});
        try testing.expectEqual(models.DefaultModel.auto, default_read.models.transcription);

        try t.loadClean("jig.models.transcription = 'openai/gpt-4o-transcribe'");
        const named_read = try t.host.readSettings(arena, .{});
        try testing.expectEqualStrings("openai/gpt-4o-transcribe", named_read.models.transcription.named);

        try t.host.setSettings(named_read);
        try t.loadClean("assert(jig.models.transcription == 'openai/gpt-4o-transcribe')");

        try t.loadClean("jig.models.transcription = false");
        const off_read = try t.host.readSettings(arena, .{});
        try testing.expectEqual(models.DefaultModel.disabled, off_read.models.transcription);

        try t.host.setSettings(off_read);
        try t.loadClean("assert(jig.models.transcription == false)");

        try t.host.setSettings(.{});
        try t.loadClean("jig.models.transcription = true");
        const bad = try t.host.readSettings(arena, .{});
        try testing.expect(std.mem.find(u8, t.lastNotice(), "jig.models.transcription") != null);
        try testing.expectEqual(models.DefaultModel.auto, bad.models.transcription);
    }
}

const test_classify_script =
    \\local questions = {
    \\  urgent = { prompt = "Urgent?", yes = "Today" },
    \\  route = { prompt = "Where?", options = { wake = "Act now", drop = "Noise" } },
    \\  impact = { prompt = "How severe?", levels = { "None", "Major" } },
    \\}
    \\local reply = assert(jig.models.classify({ model = "fake/clef", input = { a = 1 }, questions = questions }))
    \\assert(reply.model == "fake/clef" and reply.usage.input == 7)
    \\assert(reply.answers.urgent.probability == 0.9)
    \\assert(reply.answers.route.choice == "wake" and reply.answers.route.probabilities.drop == 0.25)
    \\assert(reply.answers.route.confidence == 0.5)
    \\assert(reply.answers.impact.score == 1.75 and reply.answers.impact.probabilities[2] == 0.75)
    \\local short = { route = { prompt = "Where?", options = { "wake", "drop" } } }
    \\local none, err = jig.models.classify({ input = "x", questions = short, model = "gone" })
    \\assert(none == nil and err == "unknown model", err)
    \\for _, bad in ipairs({
    \\  {}, { input = "x", questions = short }, { model = "", input = "x", questions = short },
    \\  { model = "m", input = "x" }, { model = "m", input = "x", questions = {} },
    \\  { model = "m", input = 1, questions = short },
    \\  { model = "m", input = "x", questions = { "a" } }, { model = "m", input = "x", questions = { a = {} } },
    \\  { model = "m", input = "x", questions = { a = { prompt = "?", options = { "one" } } } },
    \\  { model = "m", input = "x", questions = { a = { prompt = "?", options = { "one", "one" } } } },
    \\  { model = "m", input = "x", questions = { a = { prompt = "?",
    \\    options = { "a", "b" }, levels = { "a", "b" } } } },
    \\  { model = "m", input = "x", questions = { a = { prompt = "?", options = { "a", "b", c = "C" } } } },
    \\  { model = "m", input = "x", questions = { a = { prompt = "?", levels = { "a", "b" }, yes = "y" } } },
    \\  { model = "m", input = "x", questions = { [""] = { prompt = "?" } } },
    \\  { model = "m", input = "x", questions = { a = { prompt = "?", options = { [""] = "empty", b = "ok" } } } },
    \\  { model = "m", input = "x", questions = { a = { prompt = "?", option = { "a", "b" } } } },
    \\  { model = "m", input = "x", questions = short, bogus = 1 },
    \\  { model = "m", input = "x", questions = short, timeout = 0 },
    \\}) do assert(not pcall(jig.models.classify, bad)) end
;

const ClassifyStub = struct {
    fn classify(_: *anyopaque, _: Allocator, req: provider.ClassifyRequest) provider.ClassifyOutcome {
        const query = req.query;
        if (!std.mem.eql(u8, query.model, "fake/clef")) return .{ .err = "unknown model" };
        const valid = std.mem.eql(u8, query.input, "{\"a\":1}") and query.questions.len == 3 and
            std.mem.eql(u8, query.questions[0].name, "impact") and
            std.mem.eql(u8, query.questions[0].kind.rating[1], "Major") and
            std.mem.eql(u8, query.questions[1].kind.choice[1].description orelse "", "Act now") and
            std.mem.eql(u8, query.questions[2].kind.yesno.yes orelse "", "Today");
        if (!valid) return .{ .err = "wrong request" };
        return .{ .ok = .{ .model = "fake/clef", .usage = .{ .input = 7 }, .answers = &.{
            .{ .name = "impact", .value = .{ .rating = .{
                .score = 1.75,
                .probabilities = &.{ 0.25, 0.75 },
                .confidence = 0.5,
            } } },
            .{ .name = "route", .value = .{ .choice = .{
                .name = "wake",
                .probabilities = &.{ .{ .name = "drop", .value = 0.25 }, .{ .name = "wake", .value = 0.75 } },
                .confidence = 0.5,
            } } },
            .{ .name = "urgent", .value = .{ .yesno = 0.9 } },
        } } };
    }
};

test "jig.models.classify validates its questions and returns typed answers" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        var stub: ClassifyStub = .{};
        t.host.core = .{ .ctx = &stub, .classify = ClassifyStub.classify };
        try t.loadClean(test_classify_script);
    }
}

test "jig.models.transcribe validates args and returns reply or nil+err" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();

        const Stub = struct {
            fn transcribe(_: *anyopaque, arena: Allocator, req: provider.TranscribeRequest) provider.TranscribeOutcome {
                if (std.mem.eql(u8, req.media_type, "audio/bad")) return .{ .err = "unsupported audio" };
                const text = arena.print(
                    "{s}:{s}:{d}",
                    .{ req.model orelse "auto", req.media_type, req.data.len },
                ) catch return .oom;
                return .{ .ok = .{
                    .text = text,
                    .model = arena.dupe(u8, req.model orelse "openai/gpt-4o-transcribe") catch return .oom,
                } };
            }
        };
        var stub: Stub = .{};
        t.host.core = .{ .ctx = &stub, .transcribe = Stub.transcribe };

        try t.loadClean(
            \\assert(not pcall(jig.models.transcribe, "bad"))
            \\assert(not pcall(jig.models.transcribe, {}))
            \\assert(not pcall(jig.models.transcribe, { data = "", media_type = "audio/wav" }))
            \\assert(not pcall(jig.models.transcribe, { data = "RIFF", media_type = "" }))
            \\assert(not pcall(jig.models.transcribe, { data = "RIFF", media_type = "audio/wav", timeout = 0 }))
            \\local reply, err = jig.models.transcribe({ data = "RIFF", media_type = "audio/wav", language = "en" })
            \\assert(err == nil and reply.text == "auto:audio/wav:4" and reply.model == "openai/gpt-4o-transcribe")
            \\local bad, berr = jig.models.transcribe({ data = "x", media_type = "audio/bad", model = "m" })
            \\assert(bad == nil and berr == "unsupported audio")
        );
    }
}

test "jig.auth seeds core sources and lets Lua add or edit them" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        const arena = t.dir.arena();
        const defaults: Host.Settings = .{ .auth = &.{.{ .provider = "cloud", .env = "CLOUD_TOKEN" }} };
        try t.host.setSettings(defaults);
        try t.loadClean(
            \\assert(jig.auth.cloud.env == "CLOUD_TOKEN" and jig.auth.cloud.command == nil)
            \\jig.auth.cloud.command = { "pass", "show", "cloud" }
            \\jig.auth["local"] = { env = "LOCAL_KEY" }
        );
        const read = try t.host.readSettings(arena, defaults);
        try testing.expectEqual(2, read.auth.len);
        for (read.auth) |source| {
            if (std.mem.eql(u8, source.provider, "cloud")) {
                try testing.expectEqual(3, source.command.?.len);
                try testing.expectEqualStrings("pass", source.command.?[0]);
                try testing.expectEqualStrings("cloud", source.command.?[2]);
                try testing.expectEqualStrings("CLOUD_TOKEN", source.env.?);
            } else {
                try testing.expectEqualStrings("local", source.provider);
                try testing.expectEqualStrings("LOCAL_KEY", source.env.?);
                try testing.expectEqual(null, source.command);
            }
        }

        try t.host.setSettings(defaults);
        try t.loadClean("jig.auth.cloud.key = 'secret'");
        const refused = try t.host.readSettings(arena, defaults);
        try testing.expectStringStartsWith(t.lastNotice(), "jig.auth.cloud: unknown field key");
        try testing.expectEqual(null, refused.auth[0].command);

        for ([_][]const u8{ "jig.auth.cloud.command = 'pass show cloud'", "jig.auth.cloud.command = {}" }) |script| {
            try t.host.setSettings(defaults);
            try t.loadClean(script);
            const wrong = try t.host.readSettings(arena, defaults);
            try testing.expectStringStartsWith(t.lastNotice(), "jig.auth.cloud");
            try testing.expectEqual(null, wrong.auth[0].command);
        }
    }
}

test "ctx.set updates title, model, and thinking for the agent and ctx.title reads it back" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        const Chooser = struct {
            agent: std.ArrayList(u8) = .empty,
            model: std.ArrayList(u8) = .empty,
            level: ?protocol.Level = null,
            title: std.ArrayList(u8) = .empty,
            title_agent: std.ArrayList(u8) = .empty,

            const Self = @This();

            fn set(
                ctx: *anyopaque,
                agent: []const u8,
                model: ?[]const u8,
                level: ?protocol.Level,
            ) Host.CoreHooks.SelectionError!void {
                const self: *Self = @ptrCast(@alignCast(ctx));
                if (model) |name| if (std.mem.eql(u8, name, "nope")) return error.UnknownModel;
                self.agent.clearRetainingCapacity();
                self.agent.appendSlice(testing.allocator, agent) catch unreachable;
                if (model) |name| {
                    self.model.clearRetainingCapacity();
                    self.model.appendSlice(testing.allocator, name) catch unreachable;
                }
                if (level) |lvl| self.level = lvl;
            }

            fn getTitle(ctx: *anyopaque, _: Allocator, _: []const u8) []const u8 {
                const self: *Self = @ptrCast(@alignCast(ctx));
                return self.title.items;
            }

            fn setTitle(ctx: *anyopaque, agent: []const u8, text: []const u8) Host.CoreHooks.TitleError!void {
                const self: *Self = @ptrCast(@alignCast(ctx));
                if (std.mem.eql(u8, agent, "ended")) return error.UnknownAgent;
                self.title_agent.clearRetainingCapacity();
                self.title_agent.appendSlice(testing.allocator, agent) catch unreachable;
                self.title.clearRetainingCapacity();
                self.title.appendSlice(testing.allocator, text) catch unreachable;
            }
        };
        var chooser: Chooser = .{};
        defer chooser.agent.deinit(testing.allocator);
        defer chooser.model.deinit(testing.allocator);
        defer chooser.title.deinit(testing.allocator);
        defer chooser.title_agent.deinit(testing.allocator);
        t.host.core = .{
            .ctx = &chooser,
            .set_selection = Chooser.set,
            .title = Chooser.getTitle,
            .set_title = Chooser.setTitle,
        };
        try t.loadClean(
            \\jig.tool { name = "pick", advance = function(ctx, args)
            \\  ctx.set("model", args.model)
            \\  ctx.set("thinking", "low")
            \\  if args.title ~= nil then ctx.set("title", args.title) end
            \\  return ctx.model .. "|" .. ctx.title
            \\end }
            \\jig.tool { name = "clear_title", advance = function(ctx)
            \\  ctx.set("title", nil)
            \\  return ctx.title
            \\end }
            \\jig.on("turn_end", function(ctx) ctx.set("thinking", "max") end)
        );
        t.dir.metadata = .{ .agent_id = "call-1", .model = "cloud/big" };
        try testing.expectEqualStrings(
            "cloud/big|Ship titles",
            t.call("pick", "{\"model\":\"small\",\"title\":\"Ship titles\"}").text,
        );
        try testing.expectEqualStrings("call-1", chooser.agent.items);
        try testing.expectEqualStrings("small", chooser.model.items);
        try testing.expectEqual(.low, chooser.level);
        try testing.expectEqualStrings("call-1", chooser.title_agent.items);
        try testing.expectEqualStrings("Ship titles", chooser.title.items);

        try testing.expectEqualStrings("", t.call("clear_title", "{}").text);
        try testing.expectEqualStrings("", chooser.title.items);

        t.dir.metadata = .{ .agent_id = "ended", .model = "cloud/big" };
        try testing.expect(!t.call("clear_title", "{}").is_error);

        t.dir.metadata = .{ .agent_id = "call-1", .model = "cloud/big" };
        const failed = t.call("pick", "{\"model\":\"nope\"}");
        try testing.expect(failed.is_error);
        try testing.expect(std.mem.find(u8, failed.text, "ctx.set: unknown model nope") != null);

        t.made.turnEnd(.{ .session = "s1", .agent_id = "s1" }, null);
        try testing.expectEqualStrings("s1", chooser.agent.items);
        try testing.expectEqual(.max, chooser.level);
    }
}

test "unreadable provider or model emits notice and keeps defaults" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        const arena = t.dir.arena();
        const defaults: Host.Settings = .{ .providers = &.{.{ .name = "cloud", .url = "https://cloud.example/v1" }} };
        try t.host.setSettings(defaults);
        const cases = [_][2][]const u8{
            .{ "jig.providers.mine = { ulr = 'x' }", "jig.providers.mine: unknown field ulr" },
            .{ "jig.providers.mine = { models = {} }", "jig.providers.mine.url is required" },
            .{ "jig.providers.mine = { url = 'x', token = 't' }", "jig.providers.mine: unknown field token" },
            .{
                "jig.providers.mine = { url = 'x', models = { m = { context_window = 'big' } } }",
                "jig.providers.mine.models.m.context_window must be a whole number",
            },
            .{
                "jig.providers.mine = { url = 'x', models = { 'm' } }",
                "jig.providers.mine.models: a name must be a string",
            },
            .{
                "jig.providers.mine = { url = 'x', chat_completions = { include_usgae = true } }",
                "jig.providers.mine.chat_completions: unknown field include_usgae",
            },
            .{
                "jig.providers.mine = { url = 'x', models = { m = { chat_completions = { include_usage = 1 } } } }",
                "jig.providers.mine.models.m.chat_completions.include_usage must be a boolean",
            },
            .{
                "jig.providers.mine = { url = 'x', responses = { stroe = false } }",
                "jig.providers.mine.responses: unknown field stroe",
            },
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
}

test "jig settings seed defaults and read back init.lua changes" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        const arena = t.dir.arena();
        const defaults: Host.Settings = .{
            .resources = .{ .context = &.{"AGENTS.md"}, .skills = &.{ ".agents/skills", "/home/me/.agents/skills" } },
        };
        try t.host.setSettings(defaults);
        try t.loadClean(
            \\local resources = jig.resources
            \\assert(resources.context[1] == "AGENTS.md" and #resources.skills == 2)
            \\assert(jig.sandbox == nil and next(jig.prompt) == nil)
            \\table.insert(resources.context, "AGENTS.user.md")
            \\resources.skills = { "~/team/skills", resources.skills[1] }
            \\jig.sandbox = { write = { allow = { "." } }, network = "none", env = { allow = { "EDITOR" } } }
        );
        const read = try t.host.readSettings(arena, defaults);
        try testing.expectEqual(2, read.resources.context.len);
        try testing.expectEqualStrings("AGENTS.user.md", read.resources.context[1]);
        try testing.expectEqual(2, read.resources.skills.len);
        try testing.expectEqualStrings("~/team/skills", read.resources.skills[0]);
        try testing.expectEqualStrings(".agents/skills", read.resources.skills[1]);
        const spec = read.sandbox.?;
        try testing.expectEqualStrings(".", spec.write.allow[0]);
        try testing.expectEqual(.none, spec.network.?);
        try testing.expectEqualStrings("EDITOR", spec.env.allow[0]);
        try testing.expectEqual(0, t.host.notices.items.len);
    }
}

test "jig.compaction reads defaults and per-model overrides" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        const arena = t.dir.arena();
        try t.host.setSettings(.{});
        try t.loadClean(
            \\assert(jig.compaction.auto == true and jig.compaction.reserve == 16384 and jig.compaction.keep_recent ==
            \\  20000)
            \\jig.compaction.keep_recent = 5000
            \\jig.compaction.model = "small"
            \\jig.compaction.thinking = "low"
            \\jig.providers.p = { url = "https://example.com/", models = { big = { context_window = 1000000,
            \\  compaction = {
            \\  reserve = 400000 } } } }
        );
        const read = try t.host.readSettings(arena, .{});
        try testing.expectEqual(
            compaction.Settings{ .keep_recent = 5000, .model = read.compaction.model, .thinking = .low },
            read.compaction,
        );
        try testing.expectEqualStrings("small", read.compaction.model.?);
        const model = read.providers[0].models[0];
        try testing.expectEqual(models.CompactionLimits{ .reserve = 400000 }, model.compaction);
        try testing.expectEqual(0, t.host.notices.items.len);
    }
}

test "provider and model cache_ttl round-trip through Lua configuration" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        const arena = t.dir.arena();
        try t.host.setSettings(.{ .providers = &.{.{
            .name = "cloud",
            .url = "https://example.com/",
            .cache_ttl = 300,
            .models = &.{.{ .name = "fast", .id = "fast", .cache_ttl = 900 }},
        }} });
        try t.loadClean(
            \\assert(jig.providers.cloud.cache_ttl == 300)
            \\assert(jig.providers.cloud.models.fast.cache_ttl == 900)
            \\jig.providers.cloud.cache_ttl = 600
            \\jig.providers.cloud.models.fast.cache_ttl = 0
        );
        const read = try t.host.readSettings(arena, .{});
        try testing.expectEqual(@as(?u32, 600), read.providers[0].cache_ttl);
        try testing.expectEqual(@as(?u32, 0), read.providers[0].models[0].cache_ttl);
        try testing.expectEqual(0, t.host.notices.items.len);
    }
}

test "jig.mcp sorts servers by name and reports missing url or command field" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        const arena = t.dir.arena();
        try t.host.setSettings(.{});
        try t.loadClean(
            \\assert(next(jig.mcp) == nil)
            \\jig.mcp.work = { url = "http://localhost:8800/mcp", headers = { authorization = "Bearer ${WORK_TOKEN}" },
            \\  tools = { "search" }, events = { "pipeline.finished" }, visibility = "both", collapse = false,
            \\  description = "Work tools", icon = "cloud" }
            \\jig.mcp.docs = { url = "https://example.com/mcp", oauth = { client_id = "cid", client_secret = "${SEC}",
            \\  scopes = { "read", "write" } } }
            \\jig.mcp.gh = { command = { "github-mcp-server", "stdio" }, env = { GITHUB_TOKEN = "${GH}" },
            \\  events = jig.json.array(), sandbox = false, description = "GitHub tools", icon = "git" }
        );
        const read = try t.host.readSettings(arena, .{});
        try testing.expectEqual(3, read.mcp.len);
        try testing.expect(read.mcp[0].collapse);
        try testing.expect(!read.mcp[2].collapse);
        try testing.expectEqualStrings("docs", read.mcp[0].name);
        try testing.expectEqual(null, read.mcp[0].tools);
        try testing.expectEqual(null, read.mcp[0].events);
        try testing.expectEqual(null, read.mcp[0].description);
        try testing.expectEqual(tools.Visibility.lua, read.mcp[0].visibility);
        try testing.expectEqualStrings("cid", read.mcp[0].transport.http.oauth.client_id.?);
        try testing.expectEqualStrings("${SEC}", read.mcp[0].transport.http.oauth.client_secret.?);
        try testing.expectEqual(2, read.mcp[0].transport.http.oauth.scopes.len);
        try testing.expectEqualStrings("read", read.mcp[0].transport.http.oauth.scopes[0]);
        try testing.expectEqualStrings("gh", read.mcp[1].name);
        try testing.expectEqualStrings("github-mcp-server", read.mcp[1].transport.stdio.command[0]);
        try testing.expectEqualStrings("GITHUB_TOKEN", read.mcp[1].transport.stdio.env[0].name);
        try testing.expectEqual(mcp.SandboxMode.disabled, read.mcp[1].transport.stdio.sandbox);
        try testing.expectEqual(@as(usize, 0), read.mcp[1].events.?.len);
        try testing.expectEqualStrings("GitHub tools", read.mcp[1].description.?);
        try testing.expectEqualStrings("git", read.mcp[1].icon.?);
        try testing.expectEqual(tools.Visibility.lua, read.mcp[1].visibility);
        try testing.expectEqualStrings("work", read.mcp[2].name);
        try testing.expectEqualStrings("http://localhost:8800/mcp", read.mcp[2].transport.http.url);
        try testing.expectEqualStrings("authorization", read.mcp[2].transport.http.headers[0].name);
        try testing.expectEqualStrings("Bearer ${WORK_TOKEN}", read.mcp[2].transport.http.headers[0].value);
        try testing.expectEqualStrings("search", read.mcp[2].tools.?[0]);
        try testing.expectEqualStrings("pipeline.finished", read.mcp[2].events.?[0]);
        try testing.expectEqualStrings("Work tools", read.mcp[2].description.?);
        try testing.expectEqualStrings("cloud", read.mcp[2].icon.?);
        try testing.expectEqual(tools.Visibility.both, read.mcp[2].visibility);

        for ([_][2][]const u8{
            .{ "jig.mcp.x = { headers = {} }", "jig.mcp.x: a url or command is required" },
            .{
                "jig.mcp.x = { url = \"https://a.example\", command = { \"srv\" } }",
                "give either url or command, not both",
            },
            .{ "jig.mcp.x = { command = { \"srv\" }, headers = {} }", "apply only to HTTP MCP servers" },
            .{
                "jig.mcp.x = { url = \"https://a.example\", visibility = \"hidden\" }",
                "visibility must be one of both, direct, lua, deferred",
            },
        }) |case| {
            try t.host.setSettings(.{});
            try t.loadClean(case[0]);
            const failed = try t.host.readSettings(arena, .{});
            try testing.expectEqual(0, failed.mcp.len);
            try testing.expect(std.mem.find(u8, t.lastNotice(), case[1]) != null);
        }
    }
}

test "jig.agents reads agents by name" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        try t.host.setSettings(.{});
        try t.loadClean(
            \\local k = next(jig.agents)
            \\assert(k == "default" and next(jig.agents, k) == nil)
            \\assert(type(jig.agents.default) == "table" and next(jig.agents.default) == nil)
            \\jig.agents.default.model = "local/default"
            \\jig.agents.default.thinking = "medium"
            \\jig.agents.reviewer = { description = "Reviews.", tools = { "read", "job.wait" }, thinking = "high" }
            \\jig.agents.helper = { model = "local/qwen" }
            \\jig.agents.silent = { description = "Says nothing.", tools = {} }
        );
        const read = try t.host.readSettings(t.dir.arena(), .{});
        try testing.expectEqual(0, t.host.notices.items.len);
        try testing.expectEqual(4, read.agents.len);
        try testing.expectEqualStrings("default", read.agents[0].name);
        try testing.expectEqualStrings("local/default", read.agents[0].settings.model.?);
        try testing.expectEqual(protocol.Level.medium, read.agents[0].settings.thinking.?);
        try testing.expectEqual(null, read.agents[0].settings.tools);
        try testing.expectEqualStrings("helper", read.agents[1].name);
        try testing.expectEqualStrings("local/qwen", read.agents[1].settings.model.?);
        try testing.expectEqual(null, read.agents[1].settings.tools);
        try testing.expectEqual(0, read.agents[3].settings.tools.?.len);
        const reviewer = read.agents[2];
        try testing.expectEqualStrings("reviewer", reviewer.name);
        try testing.expectEqualStrings("Reviews.", reviewer.settings.description.?);
        try testing.expectEqualStrings("read", reviewer.settings.tools.?[0]);
        try testing.expectEqualStrings("job__wait", reviewer.settings.tools.?[1]);
        try testing.expectEqual(protocol.Level.high, reviewer.settings.thinking.?);

        try t.loadClean("jig.agents.default = { model = 'local/replaced' }");
        const replaced = try t.host.readSettings(t.dir.arena(), .{});
        try testing.expectEqual(0, t.host.notices.items.len);
        try testing.expectEqualStrings("default", replaced.agents[0].name);
        try testing.expectEqualStrings("local/replaced", replaced.agents[0].settings.model.?);
        try testing.expectEqual(null, replaced.agents[0].settings.thinking);

        try t.loadClean("jig.agents.bad = { color = 1 }");
        _ = try t.host.readSettings(t.dir.arena(), .{});
        try testing.expect(std.mem.find(u8, t.lastNotice(), "jig.agents.bad") != null);

        try t.loadClean("jig.agents.bad = { tools = 'read' }");
        _ = try t.host.readSettings(t.dir.arena(), .{});
        try testing.expect(std.mem.find(u8, t.lastNotice(), "jig.agents.bad.tools must be a list of strings") != null);
    }
}

test "jig.limits reads its defaults and updated limits" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        try t.host.setSettings(.{});
        try t.loadClean(
            \\assert(jig.limits.depth == 2 and jig.limits.agents == 64 and jig.limits.jobs == 64)
            \\jig.limits.depth = 3
            \\jig.limits.agents = 16
            \\jig.limits.jobs = 8
        );
        const read = try t.host.readSettings(t.dir.arena(), .{});
        try testing.expectEqual(agents.Limits{ .depth = 3, .agents = 16, .jobs = 8 }, read.limits);
        try testing.expectEqual(0, t.host.notices.items.len);
    }
}

test "jig.limits treats nil fields and table replacement omissions as unlimited" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        try t.host.setSettings(.{});
        try t.loadClean(
            \\jig.limits.depth = 0
            \\jig.limits.agents = nil
        );
        const partial = try t.host.readSettings(t.dir.arena(), .{});
        try testing.expectEqual(agents.Limits{ .depth = 0, .agents = null, .jobs = 64 }, partial.limits);

        try t.loadClean("jig.limits = {}");
        const replaced = try t.host.readSettings(t.dir.arena(), .{});
        try testing.expectEqual(agents.Limits{ .depth = null, .agents = null, .jobs = null }, replaced.limits);

        try t.loadClean("jig.limits = nil");
        const cleared = try t.host.readSettings(t.dir.arena(), .{});
        try testing.expectEqual(agents.Limits{ .depth = null, .agents = null, .jobs = null }, cleared.limits);
        try testing.expectEqual(0, t.host.notices.items.len);
    }
}

test "jig.compaction with a field that jig does not know gives a notice and the defaults" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        try t.host.setSettings(.{});
        try t.loadClean("jig.compaction.reserv = 5");
        const read = try t.host.readSettings(t.dir.arena(), .{});
        try testing.expectEqual(compaction.Settings{}, read.compaction);
        try testing.expectEqual(1, t.host.notices.items.len);
    }
}

test "jig.lua reads lua tool limit defaults and overrides" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        try t.host.setSettings(.{});
        try t.loadClean(
            \\assert(jig.lua.timeout == nil)
            \\assert(jig.lua.memory == 64 * 1024 * 1024)
            \\assert(jig.lua.output_bytes == 50 * 1024)
            \\assert(jig.lua.output_lines == 2000)
            \\assert(jig.lua.calls == 200)
            \\assert(jig.lua.model_calls == 50)
            \\assert(jig.lua.store_bytes == 8 * 1024 * 1024)
            \\jig.lua.calls = 50
            \\jig.lua.model_calls = 10
            \\jig.lua.store_bytes = 1024 * 1024
        );
        const read = try t.host.readSettings(t.dir.arena(), .{});
        try testing.expectEqual(@as(u32, 50), read.lua.calls);
        try testing.expectEqual(@as(u32, 10), read.lua.model_calls);
        try testing.expectEqual(@as(usize, 1024 * 1024), read.lua.store_bytes);
        try testing.expectEqual(tools.lua.default_memory_limit, read.lua.memory);
    }
}

test "jig.sandbox.commands gives each command its rules or a deny with a reason, sorted by name" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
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
        try testing.expectEqualStrings("the sandbox does not run wget", commands[3].decision.deny);
        try testing.expectEqualStrings("the sandbox does not run xh", commands[4].decision.deny);
    }
}

test "a command of the sandbox can ask the user, with or without command rules, or be a function" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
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
}

test "a function of the sandbox decides each run from its arguments and directory" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        try t.loadClean(
            \\jig.sandbox = {
            \\  commands = {
            \\    jj = function(_, run)
            \\      if run.cwd == "/elsewhere" then return { "deny", { reason = "not here" } } end
            \\      if run.args[1] == "git" and run.args[2] == "push" then return { "ask", { write = { allow = {
            \\        "/w/.jj" }
            \\        } } } end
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
            fn decide(
                j: shims.Judge,
                a: Allocator,
                f: u32,
                args: []const []const u8,
                cwd: []const u8,
            ) !sandbox.Decision {
                var live: runtime.Abandoned = .{};
                return (try j.decide(j.ctx, a, f, .{ .command = "jj", .args = args, .cwd = cwd }, "", &live)).?;
            }
        }.decide;

        try testing.expectEqualStrings(
            "/w/.jj",
            (try decide(judge, arena, function, &.{"new"}, "/w")).rules.write.allow[0],
        );
        try testing.expectEqualStrings(
            "/w/.jj",
            (try decide(judge, arena, function, &.{ "git", "push" }, "/w")).ask.write.allow[0],
        );
        try testing.expectEqual(
            @as(usize, 0),
            (try decide(judge, arena, function, &.{"log"}, "/w")).rules.write.allow.len,
        );
        try testing.expectEqualStrings("not here", (try decide(judge, arena, function, &.{"new"}, "/elsewhere")).deny);
        try testing.expectEqual(0, c.lua_gettop(t.host.vm.state));

        const before = t.host.notices.items.len;
        for ([_][]const u8{ "bad", "fail", "again" }) |arg| {
            const reason = (try decide(judge, arena, function, &.{arg}, "/w")).deny;
            try testing.expectStringStartsWith(reason, "jig.sandbox.commands.jj");
        }
        try testing.expectEqual(before + 3, t.host.notices.items.len);
        try testing.expect(std.mem.find(u8, t.lastNotice(), "must be") != null);

        var gone: runtime.Abandoned = .{};
        gone.set(io);
        try testing.expectEqual(null, try judge.decide(judge.ctx, arena, function, .{ .command = "jj" }, "", &gone));
    }
}

test "a function of the sandbox gets the context of the agent whose call runs the command" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        const Agents = struct {
            const def: agents.Definition = .{ .name = "default", .description = "" };

            fn metadata(_: *anyopaque, arena: Allocator, id: []const u8) Allocator.Error!?tools.Context.Metadata {
                if (!std.mem.eql(u8, id, "s/2")) return null;
                return .{ .agent = &def, .agent_id = try arena.dupe(u8, "s/2"), .parent = "s", .cwd = "/work/child" };
            }
        };
        t.host.core.agent_metadata = Agents.metadata;
        try t.loadClean(
            \\jig.sandbox = {
            \\  commands = {
            \\    jj = function(ctx)
            \\      return { "deny", { reason = tostring(ctx.agent and ctx.agent.id) .. " " .. ctx.cwd } }
            \\    end,
            \\  },
            \\}
        );
        const commands = (try t.host.readSettings(t.dir.arena(), .{})).sandbox.?.commands;
        const judge = t.host.judge();
        var live: runtime.Abandoned = .{};
        const decision = try judge.decide(
            judge.ctx,
            t.dir.arena(),
            commands[0].decision.function,
            .{ .command = "jj" },
            "s/2",
            &live,
        );
        try testing.expectEqualStrings("s/2 /work/child", decision.?.deny);
    }
}

test "a function of the sandbox decides while a Lua tool runs the tool that it replaced" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        const Inner = struct {
            var host: *Host = undefined;
            var function: u32 = 0;
            fn execute(_: *const tools.Tool, _: tools.Context, arena: Allocator, _: []const u8) tools.Result {
                const judge = host.judge();
                var live: runtime.Abandoned = .{};
                const decision = (judge.decide(
                    judge.ctx,
                    arena,
                    function,
                    .{ .command = "jj", .args = &.{"log"} },
                    "",
                    &live,
                ) catch null) orelse
                    return tools.plainResult(arena, "no decision", true);
                return tools.plainResult(arena, decision.deny, false);
            }
        };
        Inner.host = t.host;
        try t.builder.register(
            .{ .name = "inner", .description = "", .parameters_json = "{}", .execute = Inner.execute },
        );
        try t.loadClean(
            \\jig.sandbox = { commands = { jj = function(_, run) return { "deny", { reason = "no " .. run.args[1] } }
            \\  end }
            \\  }
            \\jig.tool { name = "inner", advance = function(ctx, args) return "[" .. ctx.tools.inner.execute(args) ..
            \\  "]"
            \\  end }
        );
        Inner.function = (try t.host.readSettings(t.dir.arena(), .{})).sandbox.?.commands[0].decision.function;
        try testing.expectEqualStrings("[no log]", t.call("inner", "{}").text);
    }
}

test "unreadable sandbox command emits notice and clears rules" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        const wrong = [_]struct { []const u8, []const u8 }{
            .{
                "jig.sandbox = { commands = { jj = 3 } }",
                "jig.sandbox.commands.jj must be a table of rules, \"deny\", { \"deny\", { reason = ... } }, " ++
                    "\"ask\", { " ++
                    "\"ask\", rules } or a function",
            },
            .{
                "jig.sandbox = { commands = { jj = \"host\" } }",
                "jig.sandbox.commands.jj must be a table of rules, \"deny\", { \"deny\", { reason = ... } }, " ++
                    "\"ask\", { " ++
                    "\"ask\", rules } or a function",
            },
            .{
                "jig.sandbox = { commands = { jj = { \"ask\", 3 } } }",
                "jig.sandbox.commands.jj: an ask takes a table of rules after it",
            },
            .{
                "jig.sandbox = { commands = { jj = { \"ask\", { commands = {} } } } }",
                "jig.sandbox.commands.jj: unknown field commands",
            },
            .{
                "jig.sandbox = { commands = { jj = { \"deny\", \"why\" } } }",
                "jig.sandbox.commands.jj: a deny takes a table such as { reason = \"...\" } after it",
            },
            .{
                "jig.sandbox = { commands = { jj = { \"deny\", { why = \"no\" } } } }",
                "jig.sandbox.commands.jj: unknown field why",
            },
            .{
                "jig.sandbox = { commands = { [\"/bin/jj\"] = \"deny\" } }",
                "jig.sandbox.commands: /bin/jj is not the name of a command",
            },
            .{ "jig.sandbox = { commands = \"jj\" }", "jig.sandbox.commands must be a table" },
            .{
                "jig.sandbox = { commands = { jj = { commands = { git = \"deny\" } } } }",
                "jig.sandbox.commands.jj: unknown field commands",
            },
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
}

test "invalid settings fall back to defaults with notices and nil clears lists" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        const arena = t.dir.arena();
        const defaults: Host.Settings = .{
            .resources = .{ .context = &.{"AGENTS.md"}, .skills = &.{"/s"} },
        };
        try t.host.setSettings(defaults);
        try t.loadClean(
            \\jig.resources.context = "AGENTS.md"
            \\jig.resources.skills = { "/a", 5 }
        );
        const read = try t.host.readSettings(arena, defaults);
        try testing.expectEqualStrings("AGENTS.md", read.resources.context[0]);
        try testing.expectEqualStrings("/s", read.resources.skills[0]);
        try testing.expect(std.mem.find(u8, t.lastNotice(), "jig.resources.context must be a list of strings") != null);

        try t.loadClean("jig.resources = { context = {}, themes = {} }");
        _ = try t.host.readSettings(arena, defaults);
        try testing.expect(std.mem.find(u8, t.lastNotice(), "jig.resources") != null);

        try t.loadClean("jig.resources = { skills = { '/b' } }");
        const cleared = try t.host.readSettings(arena, defaults);
        try testing.expectEqual(0, cleared.resources.context.len);
        try testing.expectEqualStrings("/b", cleared.resources.skills[0]);
    }
}

test "an empty list in jig.sandbox keeps the other rules" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        try t.loadClean("jig.sandbox = { read = { allow = {}, deny = { '~/.ssh' } } }");
        const read = try t.host.readSettings(t.dir.arena(), .{});
        try testing.expectEqualStrings("", t.lastNotice());
        const spec = read.sandbox orelse return error.TestUnexpectedResult;
        try testing.expectEqual(0, spec.read.allow.len);
        try testing.expectEqual(1, spec.read.deny.len);
        try testing.expectEqualStrings("~/.ssh", spec.read.deny[0]);
    }
}

test "invalid jig.sandbox enables sandbox with no rules and reports notice" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        const arena = t.dir.arena();
        const defaults: Host.Settings = .{};
        try t.host.setSettings(defaults);
        try t.loadClean("jig.sandbox = { writes = {} }");
        const read = try t.host.readSettings(arena, defaults);
        const spec = read.sandbox.?;
        try testing.expectEqual(0, spec.write.allow.len);
        try testing.expect(
            std.mem.find(u8, t.lastNotice(), "jig.sandbox: unknown field writes; the sandbox has no rules") != null,
        );
    }
}

test "jig.paths holds the places of jig, for rules that keep the agent out of them" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        try t.host.setPaths(
            .{
                .config = "/home/me/.config/jig",
                .sessions = "/home/me/.local/state/jig/sessions",
                .program = "/usr/bin/jig",
                .data = "/home/me/.local/share/jig",
                .state = "/home/me/.local/state/jig",
            },
        );
        try t.loadClean(
            \\jig.sandbox = { write = { deny = { jig.paths.config, jig.paths.sessions, jig.paths.program } } }
            \\assert(jig.paths.data == "/home/me/.local/share/jig")
            \\assert(jig.paths.state == "/home/me/.local/state/jig")
            \\assert(jig.paths.socket == nil)
            \\assert(jig.paths.missing == nil)
            \\saved_paths = jig.paths
        );
        try t.host.setPath("socket", "/tmp/jig/s1/sock");
        try t.loadClean("assert(saved_paths.socket == '/tmp/jig/s1/sock' and jig.paths.socket == '/tmp/jig/s1/sock')");
        const denied = (try t.host.readSettings(t.dir.arena(), .{})).sandbox.?.write.deny;
        try testing.expectEqualStrings("/home/me/.config/jig", denied[0]);
        try testing.expectEqualStrings("/home/me/.local/state/jig/sessions", denied[1]);
        try testing.expectEqualStrings("/usr/bin/jig", denied[2]);

        var fresh: TestHost = undefined;
        try fresh.init(io, .{});
        defer fresh.deinit();
        try fresh.loadClean("assert(jig.paths and jig.paths.config == nil)");
        try t.host.setPaths(.{ .program = "/usr/bin/jig" });
        try t.loadClean("assert(jig.paths.config == nil and jig.paths.program == '/usr/bin/jig')");
    }
}

test "jig.platform exposes the compile-time host OS and architecture" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        try t.loadClean(std.fmt.comptimePrint(
            \\assert(type(jig.platform) == "table")
            \\assert(jig.platform.os == "{s}", tostring(jig.platform.os))
            \\assert(jig.platform.arch == "{s}", tostring(jig.platform.arch))
        , .{ @tagName(builtin.os.tag), @tagName(builtin.cpu.arch) }));
    }
}

test "a Lua tool can have guidelines for the system prompt" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        try t.loadClean(
            \\jig.tool { name = "lookup", prompt = { "Look a word up before you use it.", "Say where it came from." },
            \\  advance = function() return "" end }
            \\local lookup = jig.tools.lookup
            \\table.insert(lookup.prompt, "Quote it.")
            \\jig.tool { name = "lookup", prompt = lookup.prompt, advance = function() return "" end }
        );
        try testing.expectEqualDeep(
            @as([]const []const u8, &.{ "Look a word up before you use it.", "Say where it came from.", "Quote it." }),
            t.builder.registry().find("lookup").?.prompt,
        );
        try t.load("jig.tool { name = \"bad\", prompt = \"Look it up.\", advance = function() return \"\" end }");
        try testing.expectEqualStrings(
            "init.lua:1: jig.tool: prompt must be a list of strings or a function",
            t.lastNotice(),
        );
        try t.load("jig.tool { name = \"bad\", prompt = { \"fine\", 5 }, advance = function() return \"\" end }");
        try testing.expectEqualStrings(
            "init.lua:1: jig.tool: prompt[2] must be a string",
            t.lastNotice(),
        );
        try testing.expectEqual(null, t.builder.registry().find("bad"));
    }
}

test "init.lua loads from a file and requires modules from the module directories, the first one winning" {
    var t: TestHost = undefined;
    try t.init(testing.io, .{});
    defer t.deinit();
    _ = try t.dir.write("words.lua", "return { greeting = 'hi' }");
    _ = try t.dir.write("pack/init.lua", "return { name = 'pack' }");
    const init_path = try t.dir.write("init.lua",
        \\local words = require("words")
        \\local pack = require("pack")
        \\jig.tool { name = "greet", advance = function() return words.greeting .. " " .. pack.name end }
    );
    _ = try t.dir.write("data/words.lua", "return { greeting = 'hello' }");
    _ = try t.dir.write("data/local.lua", "return {}");
    try t.host.setModuleDirs(&.{ try t.dir.path("data"), t.dir.root });
    try testLoadFile(&t, init_path);
    try testing.expectEqual(0, t.host.notices.items.len);
    try testing.expectEqualStrings("hello pack", t.call("greet", "{}").text);
    try testLoadFile(&t, try t.dir.write("local.lua", "require('local')"));
    try testing.expectEqual(0, t.host.notices.items.len);

    // No file is not an error, and a file that fails names itself.
    try testLoadFile(&t, try t.dir.path("missing.lua"));
    try testing.expectEqual(0, t.host.notices.items.len);
    try testLoadFile(&t, try t.dir.write("bad.lua", "local x = require('no_such')"));
    try testing.expectStringStartsWith(t.lastNotice(), "bad.lua:1: module 'no_such' not found");
}

fn testLoadFile(t: *TestHost, path: []const u8) !void {
    const source = Io.Dir.cwd().readFileAlloc(t.dir.tmp.io, path, t.dir.arena(), .limited(16 * 1024 * 1024)) catch |err|
        if (err == error.FileNotFound) return else return err;
    const name = try t.dir.arena().printSentinel("@{s}", .{Io.Dir.path.basename(path)}, 0);
    try t.host.loadSource(source, name);
}

test "example extensions load and run their tools and hooks" {
    var t: TestHost = undefined;
    try t.init(testing.io, .{});
    defer t.deinit();
    // The tests run in the root of the repository.
    try t.host.setModuleDirs(&.{"examples"});
    try testLoadFile(&t, "examples/init.lua");
    for (t.host.notices.items) |notice| std.debug.print("{s}\n", .{notice.text});
    try testing.expectEqual(0, t.host.notices.items.len);
    const made = t.builder.registry();
    const arena = t.dir.arena();

    // A sandbox that the user turns on, and a provider with its credential from a command.
    const settings = try t.host.readSettings(arena, .{});
    try testing.expect(settings.sandbox != null);
    try testing.expectEqualStrings("local-llm", settings.providers[0].name);
    try testing.expectEqualStrings("security", settings.auth[0].command.?[0]);

    // A tool with no arguments.
    try testing.expect(std.mem.find(u8, t.call("now", "{}").text, "T") != null);

    // An extension action that launches the web UI.
    var saw_web = false;
    for (t.host.custom_actions.inner.entries.items) |action| {
        if (std.mem.eql(u8, action.name, "ui.web")) saw_web = true;
    }
    try testing.expect(saw_web);

    // A tool that keeps state between calls and shows itself in short.
    try testing.expectEqualStrings(
        "added 1: write the docs",
        t.call("todo", "{\"action\":\"add\",\"text\":\"write the docs\"}").text,
    );
    _ = t.call("todo", "{\"action\":\"add\",\"text\":\"ship it\"}");
    _ = t.call("todo", "{\"action\":\"done\",\"id\":1}");
    const listed = t.call("todo", "{\"action\":\"list\"}");
    try testing.expectEqualStrings("[x] 1 write the docs\n[ ] 2 ship it", listed.text);
    try testing.expectEqualStrings("1 open", listed.summary[0].text);
    try testing.expectEqualStrings("{\"open\":1}", listed.details_json);
    try testing.expectEqualStrings(listed.text, listed.body[0].bundle.plain().?);
    try testing.expectEqualStrings(
        "add: ship it",
        (try made.renderCall(arena, .{}, "todo", "{\"action\":\"add\",\"text\":\"ship it\"}")).?.summary[0].text,
    );
    try testing.expect(t.call("todo", "{\"action\":\"done\",\"id\":9}").is_error);

    // A tool that takes the place of bash and runs the built-in one.
    try testing.expect(made.find("bash").?.previous != null);
    const failed_pipe = t.call(
        "bash",
        try arena.print("{{\"command\":\"false | true\",\"timeout\":10,\"cwd\":\"{s}\"}}", .{t.dir.root}),
    );
    try testing.expect(std.mem.find(u8, failed_pipe.text, "[exit code 1,") != null);

    // A tool that extends bash with a description that the call shows.
    try testing.expect(std.mem.find(u8, made.find("bash").?.parameters_json, "\"description\":{") != null);
    const bash_prompt = made.find("bash").?.prompt;
    try testing.expectEqualStrings(
        "Give each bash command a short `description` for the user.",
        bash_prompt[bash_prompt.len - 1],
    );
    const described_pipe = t.call(
        "bash",
        try arena.print(
            "{{\"command\":\"false | true\",\"timeout\":10,\"cwd\":\"{s}\",\"description\":\"Fail a pipe\"}}",
            .{t.dir.root},
        ),
    );
    try testing.expect(std.mem.find(u8, described_pipe.text, "[exit code 1,") != null);
    const described = (try made.renderCall(
        arena,
        .{},
        "bash",
        "{\"command\":\"ls\",\"description\":\"List files\"}",
    )).?;
    try testing.expectEqualStrings("List files", try tools.content.plain(arena, described.summary));
    try testing.expectEqualStrings("ls", described.body[0].bundle.get("text/x-shellscript").?.text);
    try testing.expectEqualStrings(
        "ls",
        try tools.content.plain(arena, (try made.renderCall(arena, .{}, "bash", "{\"command\":\"ls\"}")).?.summary),
    );

    // A hook that refuses a call with a reason.
    const pushed = t.call(
        "bash",
        try arena.print("{{\"command\":\"git push --force\",\"timeout\":10,\"cwd\":\"{s}\"}}", .{t.dir.root}),
    );
    try testing.expect(pushed.is_error);
    try testing.expect(std.mem.find(u8, pushed.text, "push") != null);

    // A hook that hides secrets from the model.
    const leaked = t.callAsModel(
        "bash",
        try arena.print(
            "{{\"command\":\"echo token=sk-abcdefghijklmnopqrstuvwxyz\",\"timeout\":10,\"cwd\":\"{s}\"}}",
            .{t.dir.root},
        ),
    );
    try testing.expect(std.mem.find(u8, leaked.text, "sk-abc") == null);
    try testing.expect(std.mem.find(u8, leaked.text, "[redacted]") != null);

    const sub: tools.Context.Metadata = .{ .agent = &agents.default, .agent_id = "1", .parent = "s" };
    made.turnStart(sub, null, t.host.sink);
    made.turnEnd(sub, t.host.sink);
    try testing.expectStringStartsWith(t.lastNotice(), "hid 1 secret");
    const root: tools.Context.Metadata = .{ .agent = &agents.default, .agent_id = "s" };
    made.turnStart(root, null, t.host.sink);
    made.turnEnd(root, t.host.sink);
    try testing.expectStringStartsWith(t.lastNotice(), "the turn took ");
}

test "Lua tools declare a background flag, run in background as coroutines, and read ctx.jobs" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        _ = try t.dir.write("hello.txt", "world");
        try t.loadClean(
            \\jig.tool { name = "default_bg", advance = function() return "ok" end }
            \\jig.tool { name = "never_bg", background = false, advance = function() return "fg" end }
            \\jig.tool {
            \\  name = "always_bg",
            \\  parameters = {
            \\    type = "object",
            \\    properties = {
            \\      path = { type = "string" },
            \\      background = { type = "boolean", default = true, visibility = "lua" },
            \\    },
            \\  },
            \\  advance = function(ctx, args)
            \\    ctx.output("read:")
            \\    local _, err = ctx.tools.read.execute({ path = args.path }, ctx.output)
            \\    return nil, err
            \\  end,
            \\}
            \\jig.tool {
            \\  name = "inspect_jobs",
            \\  background = false,
            \\  advance = function(ctx, args)
            \\    local listed = jig.jobs.list({ agent = ctx.agent.id })
            \\    local one = args.id and jig.jobs.get(args.id) or nil
            \\    return jig.json.encode({ count = #listed, one = one })
            \\  end,
            \\}
            \\assert(jig.tools.default_bg.background == true)
            \\assert(jig.tools.never_bg.background == false)
            \\assert(jig.tools.always_bg.parameters.properties.background.visibility == "lua")
            \\assert(jig.tools.write.background == false)
        );
        const rejected = [_]struct { []const u8, []const u8 }{
            .{
                "background = 'sometimes'",
                "jig.tool: background must be a boolean",
            },
            .{
                "parameters = { type = 'object', properties = { x = { type = 'string', visibility = 'model' } } }",
                "jig.tool: the visibility of x must be both or lua",
            },
            .{
                "parameters = { type = 'object', properties = { background = { type = 'string' } } }",
                "jig.tool: the background parameter must be a boolean",
            },
            .{
                "background = false, " ++
                    "parameters = { type = 'object', properties = { background = { type = 'boolean' } } }",
                "jig.tool: a tool with background = false cannot declare a background parameter",
            },
        };
        for (rejected) |case| {
            try t.load(try t.dir.arena().print(
                "jig.tool {{ name = 'bad_bg', {s}, advance = function() return '' end }}",
                .{case[0]},
            ));
            try testing.expectEqualStrings(
                try t.dir.arena().print("init.lua:1: {s}", .{case[1]}),
                t.lastNotice(),
            );
        }

        const made = t.builder.registry();
        var jobs: tools.Jobs = .init(testing.allocator, io);
        defer jobs.deinit();
        t.host.jobs = &jobs;
        defer t.host.jobs = null;

        var ctx = t.dir.context();
        ctx.runtime = .{ .direct_jobs = &jobs, .tools = .{ .registry = &made } };
        ctx.env.metadata = .{ .agent = &agents.default, .agent_id = "agent-a" };

        const hello_path = try t.dir.path("hello.txt");
        const started = made.call(
            ctx,
            t.dir.arena(),
            "always_bg",
            try t.dir.arena().print("{{\"background\":true,\"path\":\"{s}\"}}", .{hello_path}),
        );
        try testing.expect(!started.is_error);
        try testing.expect(std.mem.find(u8, started.text, "job 1") != null);

        const waited = made.call(ctx, t.dir.arena(), "job__wait", "{\"id\":1,\"timeout\":5}");
        try testing.expect(!waited.is_error);
        try testing.expectStringStartsWith(waited.text, "read:1│ world");

        const inspected = made.call(ctx, t.dir.arena(), "inspect_jobs", "{\"id\":1}");
        try testing.expect(!inspected.is_error);
        const parsed = try std.json.parseFromSliceLeaky(std.json.Value, t.dir.arena(), inspected.text, .{});
        try testing.expectEqual(@as(i64, 1), parsed.object.get("count").?.integer);
        const one = parsed.object.get("one").?.object;
        try testing.expectEqual(@as(i64, 1), one.get("id").?.integer);
        try testing.expectEqualStrings("always_bg", one.get("tool").?.string);
        try testing.expectEqualStrings("completed", one.get("status").?.string);
        try testing.expect(!one.contains("running"));
        try testing.expect(!one.contains("active_ago"));
        try testing.expect(std.mem.find(u8, one.get("output").?.string, "read:1│ world") != null);

        const Gate = struct {
            const Self = @This();
            started: Io.Event = .unset,
            release: Io.Event = .unset,
            fn run(self_tool: *const tools.Tool, tool_ctx: tools.Context, a: Allocator, _: []const u8) tools.Result {
                const self: *Self = @ptrCast(@alignCast(self_tool.ctx.?));
                const p = tool_ctx.call.progress.?;
                p.set(p.ctx, tool_ctx.call.call_id, "hold", "", "waiting");
                self.started.set(tool_ctx.env.io);
                self.release.waitUncancelable(tool_ctx.env.io);
                return tools.plainResult(a, "done", false);
            }
        };
        var gate: Gate = .{};
        try t.builder.register(.{
            .name = "hold",
            .description = "Holds until released.",
            .parameters_json = "{\"type\":\"object\"}",
            .ctx = &gate,
            .execute = Gate.run,
        });
        const live_reg = t.builder.registry();
        var live_ctx = ctx;
        live_ctx.runtime = .{ .direct_jobs = &jobs, .tools = .{ .registry = &live_reg } };
        const held = live_reg.call(live_ctx, t.dir.arena(), "hold", "{\"background\":true}");
        try testing.expect(!held.is_error);
        gate.started.waitUncancelable(io);
        const live_inspected = live_reg.call(live_ctx, t.dir.arena(), "inspect_jobs", "{\"id\":2}");
        try testing.expect(!live_inspected.is_error);
        const live_parsed = try std.json.parseFromSliceLeaky(std.json.Value, t.dir.arena(), live_inspected.text, .{});
        const live_one = live_parsed.object.get("one").?.object;
        try testing.expectEqualStrings("running", live_one.get("status").?.string);
        try testing.expectEqualStrings("waiting", live_one.get("progress").?.string);
        try testing.expect(live_one.contains("active_ago"));
        gate.release.set(io);
        _ = live_reg.call(live_ctx, t.dir.arena(), "job__wait", "{\"id\":2,\"timeout\":5}");

        var other = ctx;
        other.env.metadata.agent_id = "agent-b";
        const other_res = made.call(other, t.dir.arena(), "inspect_jobs", "{\"id\":1}");
        try testing.expect(!other_res.is_error);
        const other_parsed = try std.json.parseFromSliceLeaky(std.json.Value, t.dir.arena(), other_res.text, .{});
        try testing.expectEqual(@as(i64, 0), other_parsed.object.get("count").?.integer);
        const other_one = other_parsed.object.get("one").?.object;
        try testing.expectEqual(@as(i64, 1), other_one.get("id").?.integer);
        try testing.expectEqualStrings("agent-a", other_one.get("agent").?.string);
    }
}

test "jig.tool extends allows background = false on a base tool that owns a background parameter" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        const Paint = struct {
            fn run(_: *const tools.Tool, _: tools.Context, a: Allocator, args_json: []const u8) tools.Result {
                return tools.plainResult(a, args_json, false);
            }
        };
        try t.builder.register(.{
            .name = "paint",
            .description = "Draws with a background color.",
            .parameters_json = "{\"type\":\"object\",\"properties\":{\"background\":{\"type\":\"string\"}}}",
            .background = false,
            .execute = Paint.run,
        });
        try t.loadClean(
            \\jig.tool { name = "paint_wrap", extends = "paint", background = false }
        );
        const wrapped = t.builder.registry().find("paint_wrap").?;
        try testing.expect(!wrapped.background);
        try testing.expectEqualStrings(
            "{\"background\":\"blue\"}",
            t.call("paint_wrap", "{\"background\":\"blue\"}").text,
        );

        try t.load("jig.tool { name = 'paint_bad', extends = 'paint', background = true }");
        try testing.expectEqualStrings(
            "init.lua:1: jig.tool: the background parameter must be a boolean",
            t.lastNotice(),
        );
    }
}

test "Lua tool sees ctx.background and does not leak background to sub-tool calls" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        try t.loadClean(
            \\jig.tool {
            \\  name = "probe_bg",
            \\  advance = function(ctx, _args)
            \\    return ctx.background and "bg" or "fg"
            \\  end,
            \\}
            \\jig.tool {
            \\  name = "outer_bg",
            \\  advance = function(ctx, _args)
            \\    local inner = ctx.tools.probe_bg.execute({})
            \\    return (ctx.background and "bg" or "fg") .. ":" .. inner
            \\  end,
            \\}
        );
        const made = t.builder.registry();
        var jobs: tools.Jobs = .init(testing.allocator, io);
        defer jobs.deinit();
        t.host.jobs = &jobs;
        defer t.host.jobs = null;

        var ctx = t.dir.context();
        ctx.runtime = .{ .direct_jobs = &jobs, .tools = .{ .registry = &made } };
        ctx.env.metadata = .{ .agent = &agents.default, .agent_id = "agent-a" };

        const fg = made.call(ctx, t.dir.arena(), "probe_bg", "{}");
        try testing.expect(!fg.is_error);
        try testing.expectEqualStrings("fg", fg.text);

        const started = made.call(ctx, t.dir.arena(), "outer_bg", "{\"background\":true}");
        try testing.expect(!started.is_error);
        const waited = made.call(ctx, t.dir.arena(), "job__wait", "{\"id\":1,\"timeout\":5}");
        try testing.expect(!waited.is_error);
        try testing.expectStringStartsWith(waited.text, "bg:fg\n");
    }
}

test "Lua job retains structured results across waits" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        try t.loadClean(
            \\jig.tool {
            \\  name = "structured",
            \\  advance = function()
            \\    return { job = "inner", items = { false, { ok = false } } }
            \\  end,
            \\}
        );
        const made = t.builder.registry();
        var jobs: tools.Jobs = .init(testing.allocator, io);
        defer jobs.deinit();
        t.host.jobs = &jobs;
        defer t.host.jobs = null;

        var ctx = t.dir.context();
        ctx.runtime = .{ .direct_jobs = &jobs, .tools = .{ .registry = &made } };
        ctx.env.metadata = .{ .agent = &agents.default, .agent_id = "agent-a" };

        const started = made.call(ctx, t.dir.arena(), "structured", "{\"background\":true}");
        try testing.expect(!started.is_error);
        var abort: Latch = .{};
        var results: [2][]const u8 = undefined;
        for (&results) |*details| {
            const waited = (try jobs.wait(t.dir.arena(), "agent-a", 1, 5000, &abort, null)).?;
            try testing.expectEqual(tools.Jobs.Status.completed, waited.report.status.?);
            details.* = waited.report.details_json;
        }
        const reply = made.call(ctx, t.dir.arena(), "job__wait", "{\"id\":1,\"timeout\":5}");
        try testing.expect(!reply.is_error);
        const data = try std.json.parseFromSliceLeaky(std.json.Value, t.dir.arena(), reply.details_json, .{});
        try testing.expectEqualStrings("completed", data.object.get("status").?.string);
        const final = data.object.get("result").?.object;
        try testing.expectEqualStrings("inner", final.get("job").?.string);
        try testing.expect(!final.get("items").?.array.items[1].object.get("ok").?.bool);
        jobs.shutdown();
        for (results) |details| {
            const value = try std.json.parseFromSliceLeaky(std.json.Value, t.dir.arena(), details, .{});
            try testing.expectEqualStrings("inner", value.object.get("job").?.string);
            const items = value.object.get("items").?.array.items;
            try testing.expectEqual(2, items.len);
            try testing.expect(!items[0].bool);
            try testing.expect(!items[1].object.get("ok").?.bool);
        }
    }
}

test "Lua background wrapper finishes after bash exits" {
    var t: TestHost = undefined;
    try t.init(testing.io, .{});
    defer t.deinit();
    const note_path = try t.dir.write("note.txt", "ok\n");
    try t.loadClean(
        \\local bash = jig.tools.bash
        \\local parameters = bash.parameters
        \\parameters.properties.description = { type = "string" }
        \\jig.tool {
        \\  name = "bash",
        \\  description = bash.description,
        \\  prompt = bash.prompt,
        \\  parameters = parameters,
        \\  advance = function(ctx, args)
        \\    if args.check_read then
        \\      local file, err = ctx.tools.read.execute({ path = args.check_read })
        \\      assert(not err and file.content:find("ok"), "helper read must run in foreground")
        \\      args.check_read = nil
        \\    end
        \\    local watch
        \\    if args.description == "watch" then
        \\      watch = function(chunk) ctx.output(chunk) end
        \\    end
        \\    args.description = nil
        \\    local result, err = ctx.tools.bash.execute(args, watch)
        \\    assert(not err)
        \\    return { message = "wrapper finished: " .. result.code }
        \\  end,
        \\}
    );
    const made = t.builder.registry();
    var jobs: tools.Jobs = .init(testing.allocator, testing.io);
    defer jobs.deinit();
    t.host.jobs = &jobs;
    defer t.host.jobs = null;

    var ctx = t.dir.context();
    ctx.runtime = .{ .direct_jobs = &jobs, .tools = .{ .registry = &made } };
    ctx.env.metadata = .{ .agent = &agents.default, .agent_id = "agent-a" };

    try testing.expect(!t.dir.call("bash", .{ .command = "mkfifo gate", .cwd = t.dir.root }).is_error);
    const args_json = try std.json.Stringify.valueAlloc(t.dir.arena(), .{
        .command = "read < gate; echo done; exit 7",
        .timeout = 1,
        .cwd = t.dir.root,
        .description = "slow command",
        .check_read = note_path,
        .background = true,
    }, .{});
    const started = made.call(ctx, t.dir.arena(), "bash", args_json);
    try testing.expect(!started.is_error);
    try testing.expectStringStartsWith(started.text, "[started job 1 (bash) in the background;");

    var abort: Latch = .{};
    const pending = (try jobs.wait(t.dir.arena(), "agent-a", 1, 1250, &abort, null)).?;
    try testing.expect(pending.timed_out);
    const release = t.dir.call("bash", .{ .command = "echo go > gate", .cwd = t.dir.root, .timeout = 3 });
    try testing.expect(!release.is_error);
    const waited = made.call(ctx, t.dir.arena(), "job__wait", "{\"id\":1,\"timeout\":5}");
    try testing.expect(!waited.is_error);
    try testing.expect(std.mem.find(u8, waited.text, "timed out") == null);
    try testing.expect(std.mem.find(u8, waited.text, "done") != null);
    try testing.expect(std.mem.find(u8, waited.text, "exit code 7") != null);
    const report = (try jobs.read(t.dir.arena(), "agent-a", 1)).?;
    try testing.expectEqualStrings("{\"message\":\"wrapper finished: 7\"}", report.details_json);

    const watched_json = try std.json.Stringify.valueAlloc(t.dir.arena(), .{
        .command = "read < gate; echo watched; exit 7",
        .timeout = 1,
        .cwd = t.dir.root,
        .description = "watch",
        .background = true,
    }, .{});
    const watched = made.call(ctx, t.dir.arena(), "bash", watched_json);
    try testing.expect(!watched.is_error);
    const watching = (try jobs.wait(t.dir.arena(), "agent-a", 2, 1250, &abort, null)).?;
    try testing.expect(watching.timed_out);
    const resume_watch = t.dir.call("bash", .{ .command = "echo go > gate", .cwd = t.dir.root, .timeout = 3 });
    try testing.expect(!resume_watch.is_error);
    const finished = (try jobs.wait(t.dir.arena(), "agent-a", 2, 5000, &abort, null)).?;
    try testing.expectEqual(tools.Jobs.Status.completed, finished.report.status.?);
    try testing.expectEqualStrings(report.details_json, finished.report.details_json);
    try testing.expectEqual(1, std.mem.count(u8, finished.report.text, "watched"));
    try testing.expectEqual(1, std.mem.count(u8, waited.text, "done"));
}

test "Lua tool prompt function builds guidelines from ctx.tools and falls back on error" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        try t.loadClean(
            \\jig.tool {
            \\  name = "dyn_prompt",
            \\  description = "Dynamic prompt tool.",
            \\  prompt = function(ctx)
            \\    local lines = { "Base line." }
            \\    if ctx.tools.lua and ctx.tools.lua.visibility == "direct" then
            \\      table.insert(lines, "Lua is enabled (background " .. tostring(ctx.tools.lua.background) .. ").")
            \\    end
            \\    return lines
            \\  end,
            \\  advance = function() return "ok" end,
            \\}
            \\jig.tool {
            \\  name = "nil_prompt",
            \\  prompt = function() return nil end,
            \\  advance = function() return "ok" end,
            \\}
            \\jig.tool {
            \\  name = "bad_prompt",
            \\  prompt = function() error("boom") end,
            \\  advance = function() return "ok" end,
            \\}
            \\assert(type(jig.tools.dyn_prompt.prompt) == "function")
        );
        const arena = t.dir.arena();
        const made = t.builder.registry();
        const dyn = made.find("dyn_prompt").?;
        try testing.expect(dyn.prompt_for != null);

        var with_lua: tools.Set = .empty;
        try with_lua.put(arena, "dyn_prompt", try dyn.definition(arena));
        try with_lua.put(arena, "lua", .{
            .description = "Run lua.",
            .parameters_json = "{}",
            .visibility = .direct,
            .background = true,
        });
        const lines_with = try dyn.prompt_for.?(dyn, arena, dyn.prompt, with_lua);
        try testing.expectEqual(@as(usize, 2), lines_with.len);
        try testing.expectEqualStrings("Base line.", lines_with[0]);
        try testing.expectEqualStrings("Lua is enabled (background true).", lines_with[1]);

        var without_lua: tools.Set = .empty;
        try without_lua.put(arena, "dyn_prompt", try dyn.definition(arena));
        const lines_without = try dyn.prompt_for.?(dyn, arena, dyn.prompt, without_lua);
        try testing.expectEqual(@as(usize, 1), lines_without.len);
        try testing.expectEqualStrings("Base line.", lines_without[0]);

        const nil_tool = made.find("nil_prompt").?;
        const nil_lines = try nil_tool.prompt_for.?(nil_tool, arena, &.{"kept"}, without_lua);
        try testing.expectEqual(@as(usize, 0), nil_lines.len);

        const bad_tool = made.find("bad_prompt").?;
        const fallback = try bad_tool.prompt_for.?(bad_tool, arena, &.{"fallback"}, without_lua);
        try testing.expectEqual(@as(usize, 1), fallback.len);
        try testing.expectEqualStrings("fallback", fallback[0]);
        try testing.expect(t.host.notices.items.len > 0);
    }
}

test "jig.tool sets, inherits, and clears opaque icon names" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        const arena = t.dir.arena();

        try t.loadClean(
            \\jig.tool {
            \\  name = "base_icon",
            \\  icon = "rocket",
            \\  advance = function() return "ok" end,
            \\}
            \\jig.tool {
            \\  name = "inherited_icon",
            \\  extends = "base_icon",
            \\}
            \\jig.tool {
            \\  name = "overridden_icon",
            \\  extends = "base_icon",
            \\  icon = "spark",
            \\}
            \\jig.tool {
            \\  name = "cleared_icon",
            \\  extends = "base_icon",
            \\  icon = false,
            \\}
            \\assert(jig.tools.base_icon.icon == "rocket")
            \\assert(jig.tools.inherited_icon.icon == "rocket")
            \\assert(jig.tools.overridden_icon.icon == "spark")
            \\assert(jig.tools.cleared_icon.icon == nil)
        );
        const made = t.builder.registry();
        const base = (try made.renderCall(arena, .{ .cwd = "/tmp" }, "base_icon", "{}")).?;
        const inherited = (try made.renderCall(arena, .{ .cwd = "/tmp" }, "inherited_icon", "{}")).?;
        const overridden = (try made.renderCall(arena, .{ .cwd = "/tmp" }, "overridden_icon", "{}")).?;
        const cleared = (try made.renderCall(arena, .{ .cwd = "/tmp" }, "cleared_icon", "{}")).?;
        try testing.expectEqualStrings("rocket", base.icon.?);
        try testing.expectEqualStrings("rocket", inherited.icon.?);
        try testing.expectEqualStrings("spark", overridden.icon.?);
        try testing.expectEqual(@as(?[]const u8, null), cleared.icon);
    }
}

test "a background wrapper retains its checkpoint while the original continues" {
    const Gate = struct {
        const Self = @This();

        independent: Latch = .{},
        entered: Latch = .{},
        release: Latch = .{},
        ends: std.atomic.Value(u32) = .init(0),

        fn begin(_: *const tools.Tool, _: tools.Context, arena: Allocator, _: []const u8) tools.Result {
            return tools.continueWith(arena, .{ .inner = true });
        }

        fn step(
            inner_tool: *const tools.Tool,
            ctx: tools.Context,
            arena: Allocator,
            step_args: []const u8,
            saved: ?[]const u8,
        ) tools.Result {
            const state = saved orelse return begin(inner_tool, ctx, arena, step_args);
            const self: *Self = @ptrCast(@alignCast(inner_tool.ctx orelse unreachable));
            if (!std.mem.eql(u8, state, "{\"inner\":true}")) return tools.fail(arena, "wrong inner state", .{});
            if (ctx.call.background and ctx.call.job_id != null) {
                self.independent.set(ctx.env.io);
            } else if (ctx.call.background or ctx.call.job_id != null or !ctx.call.in_background) {
                return tools.fail(arena, "unexpected nested authority", .{});
            } else self.entered.set(ctx.env.io);
            if (!self.release.wait(ctx.env.io, .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } })) {
                return tools.fail(arena, "gate timed out", .{});
            }
            return tools.plainResult(arena, "inner", false);
        }

        fn send(raw: *anyopaque, _: []const u8, _: []const u8, _: u32, _: []const u8, _: tools.content.Body) void {
            const self: *Self = @ptrCast(@alignCast(raw));
            _ = self.ends.fetchAdd(1, .monotonic);
        }
    };
    for ([_][]const u8{ "direct", "watch", "other", "shell", "stop", "script" }) |mode| {
        var gate: Gate = .{};
        const io = testing.io;
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        const arena = t.dir.arena();
        for ([_][]const u8{ "original", "other" }) |name| {
            try t.builder.register(.{
                .name = name,
                .description = "Pauses during a continuation.",
                .parameters_json = "{\"type\":\"object\"}",
                .ctx = &gate,
                .advance = Gate.step,
                .callback = true,
            });
        }
        try t.loadClean(
            \\jig.tool {
            \\  extends = "original",
            \\  advance = function(ctx, args, state)
            \\    if state == nil then return nil, nil, { outer = args.mode } end
            \\    assert(state.outer, "outer continue state missing")
            \\    local watch
            \\    if state.outer == "watch" or state.outer == "stop" then
            \\      watch = function(value)
            \\        if state.outer == "stop" then return false end
            \\      end
            \\    end
            \\    if state.outer == "shell" then
            \\      local shell = assert(ctx.tools.bash.execute({ command = "exit 7", background = true }))
            \\      assert(shell.code == 7 and shell.job == nil)
            \\    end
            \\    if state.outer == "script" then
            \\      local script = "local j = assert(jig.tools.other({background=true})); return j.job"
            \\      assert(ctx.tools.lua.execute({ script = script }))
            \\    end
            \\    local inner = state.outer == "other" and ctx.tools.other or ctx.tools.original
            \\    local result, err = inner.execute({}, watch)
            \\    if err then return nil, err end
            \\    if state.outer == "stop" then assert(result == false) end
            \\    return "wrapper:" .. tostring(result)
            \\  end,
            \\}
        );
        const made = t.builder.registry();
        var jobs: tools.Jobs = .init(testing.allocator, io);
        defer jobs.deinit();
        jobs.listen(.{ .ctx = &gate, .send = Gate.send });
        defer gate.release.set(io);
        t.host.jobs = &jobs;
        defer t.host.jobs = null;
        var ctx = t.dir.context();
        ctx.runtime = .{ .direct_jobs = &jobs, .tools = .{ .registry = &made } };
        ctx.env.metadata = .{ .agent = &agents.default, .agent_id = "agent-a" };

        const args = try std.json.Stringify.valueAlloc(arena, .{ .mode = mode, .background = true }, .{});
        const started = made.call(ctx, arena, "original", args);
        try testing.expect(!started.is_error);
        try testing.expect(gate.entered.wait(io, .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } }));
        const script = std.mem.eql(u8, mode, "script");
        const count: usize = if (script) 2 else 1;
        if (script) try testing.expect(gate.independent.wait(io, .{ .duration = .{
            .raw = .fromSeconds(5),
            .clock = .awake,
        } }));
        const records = try jobs.continuing(arena, "agent-a");
        try testing.expectEqual(count, records.len);
        const saved = if (records[0].id == 1) records[0] else records[1];
        const expected = try std.json.Stringify.valueAlloc(arena, .{ .outer = mode }, .{});
        try testing.expectEqualStrings(expected, saved.state);
        try testing.expect(!saved.steps_ended);
        try testing.expectEqual(count, jobs.running());
        gate.release.set(io);
        var abort: Latch = .{};
        const done = (try jobs.wait(arena, "agent-a", 1, 5000, &abort, null)).?;
        const final = if (std.mem.eql(u8, mode, "stop")) "wrapper:false" else "wrapper:inner";
        try testing.expectEqualStrings(final, done.report.text);
        if (script) {
            const child = (try jobs.wait(arena, "agent-a", 2, 5000, &abort, null)).?;
            try testing.expectEqualStrings("inner", child.report.text);
        }
        jobs.shutdown();
        try testing.expectEqual(count, gate.ends.load(.monotonic));
        try testing.expectEqual(1, try jobs.resumeCall(ctx, made.find(saved.tool), saved));
        const resumed = (try jobs.wait(arena, "agent-a", 1, 5000, &abort, null)).?;
        try testing.expectEqual(tools.Jobs.Status.completed, resumed.report.status.?);
        try testing.expectEqualStrings(final, resumed.report.text);
        jobs.shutdown();
        try testing.expectEqual(count * 2, gate.ends.load(.monotonic));
    }
}

test "a Lua tool resumes from its saved state" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        const arena = t.dir.arena();

        try t.loadClean(
            \\jig.tool {
            \\  name = "count",
            \\  parameters = { type = "object" },
            \\  advance = function(ctx, args, state)
            \\    if state == nil then return nil, nil, { n = args.from, seen = {} } end
            \\    table.insert(state.seen, state.n)
            \\    if state.n < 3 then return nil, nil, { n = state.n + 1, seen = state.seen } end
            \\    return table.concat(state.seen, ",")
            \\  end,
            \\}
            \\jig.tool {
            \\  name = "unused",
            \\  advance = function(ctx)
            \\    local unused = { n = 1 }
            \\    return "done"
            \\  end,
            \\}
            \\jig.tool {
            \\  name = "no_steps",
            \\  advance = function(ctx) return 1, nil, nil, 4 end,
            \\}
            \\jig.tool {
            \\  name = "bad_state",
            \\  advance = function(ctx) return nil, nil, { f = print } end,
            \\}
            \\jig.tool {
            \\  name = "failing",
            \\  advance = function(ctx, args, state)
            \\    if state == nil then return nil, nil, { n = 1 } end
            \\    return nil, "lost"
            \\  end,
            \\}
        );

        try testing.expectEqualStrings("1,2,3", t.call("count", "{\"from\":1}").text);
        try testing.expectEqualStrings("done", t.call("unused", "{}").text);

        const no_steps = t.call("no_steps", "{}");
        try testing.expect(no_steps.is_error);
        const missing = "advance: expected at most three return values";
        try testing.expect(std.mem.find(u8, no_steps.text, missing) != null);

        const bad_state = t.call("bad_state", "{}");
        try testing.expect(bad_state.is_error);
        try testing.expect(std.mem.find(u8, bad_state.text, "advance:") != null);

        const failing = t.call("failing", "{}");
        try testing.expect(failing.is_error);
        try testing.expectEqualStrings("lost", failing.text);

        const made = t.builder.registry();
        var ctx = t.dir.context();
        ctx.runtime.?.tools = .{ .registry = &made };
        const resumed = made.find("count").?.resumeFrom(ctx, arena, "{}", "{\"n\":2,\"seen\":[7]}");
        try testing.expectEqualStrings("7,2,3", resumed.text);
    }
}

test "a step rejects oversized state and errors with state" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();

        try t.loadClean(
            \\jig.tool {
            \\  name = "too_big",
            \\  advance = function(ctx)
            \\    return nil, nil, { blob = string.rep("x", 256 * 1024) }
            \\  end,
            \\}
            \\jig.tool {
            \\  name = "cont_err",
            \\  advance = function(ctx)
            \\    return nil, "boom", { n = 1 }
            \\  end,
            \\}
        );

        const big = t.call("too_big", "{}");
        try testing.expect(big.is_error);
        try testing.expect(std.mem.find(u8, big.text, "advance: state exceeds") != null);

        const cont_err = t.call("cont_err", "{}");
        try testing.expect(cont_err.is_error);
        try testing.expect(std.mem.find(u8, cont_err.text, "an error cannot accompany") != null);
        try testing.expectEqualStrings("", cont_err.details_json);
    }
}

test "jig.tool two-level extends inherits step and runs derived renderresult once" {
    const NativeStepper = struct {
        fn execute(_: *const tools.Tool, _: tools.Context, arena: Allocator, _: []const u8) tools.Result {
            var res = tools.continueWith(arena, .{ .n = @as(u32, 41) });
            res.has_result = true;
            res.text = "started";
            res.details_json = "{\"val\":10}";
            return res;
        }

        fn step(
            target_tool: *const tools.Tool,
            context: tools.Context,
            arena: Allocator,
            step_args: []const u8,
            saved: ?[]const u8,
        ) tools.Result {
            const state_json = saved orelse return execute(target_tool, context, arena, step_args);
            const parsed = std.json.parseFromSliceLeaky(struct { n: u32 }, arena, state_json, .{}) catch unreachable;
            var res = tools.plainResult(arena, "native done", false);
            res.details_json = arena.print("{{\"val\":{d}}}", .{parsed.n + 1}) catch "";
            return res;
        }
    };

    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();

        try t.builder.register(.{
            .name = "native_step",
            .description = "Native stepper.",
            .parameters_json = "{}",
            .advance = NativeStepper.step,
        });
        try t.loadClean(
            \\jig.tool { name = "via_native", advance = function(ctx, args, state)
            \\  return ctx.tools.native_step.advance(args, state)
            \\end }
            \\jig.tool { name = "compare_trace", advance = function(ctx)
            \\  for _, tool in ipairs({ctx.tools.native_step, ctx.tools.via_native}) do
            \\    local r, e, s = tool.advance({})
            \\    assert(not e and r.val == 10 and s.n == 41)
            \\    local final, err, next = tool.advance({}, s)
            \\    assert(not err and final.val == 42 and next == nil)
            \\    assert(tool.execute({}).val == 42)
            \\  end
            \\  return "matched"
            \\end }
            \\a_renders = 0
            \\c_renders = 0
            \\nat_renders = 0
            \\jig.tool {
            \\  name = "step_a",
            \\  advance = function(ctx, args, state)
            \\    if state == nil then return nil, nil, { n = 1 } end
            \\    return { val = state.n + 1 }
            \\  end,
            \\  renderresult = function(_, r)
            \\    a_renders = a_renders + 1
            \\    return "A:" .. tostring(r.result.val)
            \\  end,
            \\}
            \\jig.tool { name = "step_b", extends = "step_a" }
            \\jig.tool {
            \\  name = "step_c",
            \\  extends = "step_b",
            \\  renderresult = function(_, r)
            \\    c_renders = c_renders + 1
            \\    return "C:" .. tostring(r.result.val)
            \\  end,
            \\}
            \\jig.tool { name = "nat_b", extends = "native_step" }
            \\jig.tool {
            \\  name = "nat_c",
            \\  extends = "nat_b",
            \\  renderresult = function(_, r)
            \\    nat_renders = nat_renders + 1
            \\    return "NC:" .. tostring(r.result.val)
            \\  end,
            \\}
            \\jig.tool {
            \\  name = "counts",
            \\  advance = function()
            \\    return string.format("%d,%d,%d", a_renders, c_renders, nat_renders)
            \\  end,
            \\}
        );

        try testing.expectEqualStrings("matched", t.call("compare_trace", "{\"background\":false}").text);
        const res_c = t.call("step_c", "{}");
        try testing.expect(!res_c.is_error);
        try testing.expectEqualStrings("C:2", res_c.summary[0].text);

        const res_nat = t.call("nat_c", "{\"background\":false}");
        try testing.expect(!res_nat.is_error);
        try testing.expectEqualStrings("NC:42", res_nat.summary[0].text);

        try testing.expectEqualStrings("0,1,1", t.call("counts", "{}").text);

        var jobs: tools.Jobs = .init(testing.allocator, io);
        defer jobs.deinit();
        const made = t.builder.registry();
        var bg_ctx = t.dir.context();
        bg_ctx.runtime = .{ .direct_jobs = &jobs, .tools = .{ .registry = &made } };
        bg_ctx.env.metadata = .{ .agent = &agents.default, .agent_id = "s" };

        const res_bg = made.call(bg_ctx, t.dir.arena(), "nat_c", "{}");
        try testing.expect(!res_bg.is_error);
        try testing.expectEqualStrings("NC:10", res_bg.summary[0].text);
        const waited = made.call(bg_ctx, t.dir.arena(), "job__wait", "{\"id\":1,\"timeout\":5}");
        try testing.expect(!waited.is_error);
        try testing.expectEqualStrings("0,1,3", t.call("counts", "{}").text);
    }
}

test "tool namespace registers members and delegates through ctx.tools" {
    var t: TestHost = undefined;
    try t.init(testing.io, .{});
    defer t.deinit();
    try t.loadClean(
        \\jig.tool { name = "documents.search", advance = function() return "found" end }
        \\jig.tool { name = "documents.list", visibility = "both", icon = "search", advance = function(ctx)
        \\  local text, err = ctx.tools.documents.search.execute({})
        \\  assert(not err, err)
        \\  return text
        \\end }
        \\jig.tool { name = "documents.plain", icon = false, advance = function() return "" end }
        \\jig.tool.namespaces.work = { collapse = true, icon = "folder" }
        \\jig.tool { name = "work.find-all", extends = "documents.search" }
        \\jig.tool.namespaces.empty_icon = { icon = "" }
        \\jig.tool { name = "empty_icon.inherited", extends = "documents.search" }
        \\jig.tool { name = "empty_icon.bare", advance = function() return "" end }
        \\jig.tool.namespaces.documents = { description = "Project files", visibility = "lua", icon = "book" }
        \\assert(jig.tools.work["find-all"].name == "work.find-all")
        \\assert(jig.tools.documents.search.name == "documents.search")
        \\assert(jig.tools.documents__search == nil)
        \\for _, name in ipairs { "a.b.c", "a__b", "a.", ".b", "a_.b", "read.member", "documents" } do
        \\  assert(not pcall(jig.tool, { name = name, advance = function() end }), name)
        \\end
        \\jig.on("tool_call", function(_, call)
        \\  if call.name ~= "documents.search" and call.name ~= "documents.list" then return "wrong name" end
        \\end)
        \\jig.tool { extends = "documents.search", description = "Search" }
    );
    _ = try t.host.finishInit(t.dir.arena(), .{});
    try testing.expectEqual(0, t.host.notices.items.len);
    const made = t.builder.registry();
    const search = made.find("documents__search").?;
    try testing.expect(!search.collapse);
    try testing.expect(made.find("work__find-all").?.collapse);
    try testing.expectEqualStrings("Project files", search.namespace_description.?);
    try testing.expectEqualStrings("book", search.icon.?);
    try testing.expectEqualStrings("search", made.find("documents__list").?.icon.?);
    try testing.expectEqual(@as(?[]const u8, null), made.find("documents__plain").?.icon);
    try testing.expectEqualStrings("folder", made.find("work__find-all").?.icon.?);
    try testing.expectEqualStrings("book", made.find("empty_icon__inherited").?.icon.?);
    try testing.expectEqual(@as(?[]const u8, null), made.find("empty_icon__bare").?.icon);
    try testing.expectEqual(tools.Visibility.lua, search.visibility);
    try testing.expectEqual(tools.Visibility.both, made.find("documents__list").?.visibility);
    const result = t.call("documents__list", "{}");
    try testing.expect(!result.is_error);
    try testing.expectEqualStrings("found", result.text);
}

test "namespace settings are validated at the end of init" {
    var t: TestHost = undefined;
    try t.init(testing.io, .{});
    defer t.deinit();
    try t.loadClean(
        \\jig.tool.namespaces.valid = { visibility = "lua" }
        \\jig.tool { name = "valid.search", extends = "read" }
        \\jig.tool.namespaces.bad = { icon = 42 }
        \\jig.tool { name = "bad.search", extends = "read" }
    );
    _ = try t.host.finishInit(t.dir.arena(), .{});
    try testing.expect(std.mem.find(u8, t.lastNotice(), "icon") != null);
    try testing.expectEqual(tools.Visibility.lua, t.builder.registry().find("valid__search").?.visibility);
}

test "ctx.tools hides namespaces without usable tools while keeping extends and replacement access" {
    var t: TestHost = undefined;
    try t.init(testing.io, .{});
    defer t.deinit();
    try t.loadClean(
        \\jig.tool { name = "documents.search", advance = function() return "base" end }
        \\jig.tool { name = "documents.list", advance = function() return "listed" end }
        \\jig.tool {
        \\  name = "probe",
        \\  advance = function(ctx)
        \\    local parts = {
        \\      "docs=" .. tostring(ctx.tools.documents ~= nil),
        \\      "remote=" .. tostring(ctx.tools.remote ~= nil),
        \\      "read=" .. tostring(ctx.tools.read ~= nil),
        \\    }
        \\    if ctx.tools.documents then
        \\      parts[#parts + 1] = "search=" .. tostring(ctx.tools.documents.search ~= nil)
        \\      parts[#parts + 1] = "list=" .. tostring(ctx.tools.documents.list ~= nil)
        \\    end
        \\    if ctx.tools.remote then
        \\      parts[#parts + 1] = "ping=" .. tostring(ctx.tools.remote.ping ~= nil)
        \\    end
        \\    return table.concat(parts, ",")
        \\  end,
        \\}
        \\jig.tool {
        \\  name = "wrapper",
        \\  extends = "documents.search",
        \\  advance = function(ctx)
        \\    assert(ctx.tools.documents ~= nil)
        \\    local text, err = ctx.tools.documents.search.execute({})
        \\    assert(not err, err)
        \\    return "wrapped:" .. text
        \\  end,
        \\}
        \\jig.tool {
        \\  extends = "documents.search",
        \\  advance = function(ctx)
        \\    assert(ctx.tools.documents ~= nil)
        \\    local text, err = ctx.tools.documents.search.execute({})
        \\    assert(not err, err)
        \\    return "replaced:" .. text
        \\  end,
        \\}
    );
    var remote: tools.Tool = .{
        .name = "remote__ping",
        .description = "Pings.",
        .parameters_json = "{}",
        .execute = noopTool,
    };
    const Provider = struct {
        fn list(ptr: *anyopaque, arena: Allocator) Allocator.Error![]const *const tools.Tool {
            const target: *tools.Tool = @ptrCast(@alignCast(ptr));
            return arena.dupe(*const tools.Tool, &.{target});
        }
        fn settle(_: *anyopaque, _: *Latch, _: Io.Duration) registry.Registry.Settled {
            return .ready;
        }
    };
    t.made = t.builder.registry();
    t.made.dynamic = .{ .ctx = &remote, .list = Provider.list, .settle = Provider.settle };
    t.host.tool_registry = &t.made;
    defer t.host.tool_registry = null;

    var restricted_ctx = t.dir.context();
    restricted_ctx.runtime = .{
        .tools = .{ .registry = &t.made, .policy = .{ .allow = &.{ "read", "probe", "wrapper" } } },
    };
    const none_res = t.made.call(restricted_ctx, t.dir.arena(), "probe", "{}");
    try testing.expect(!none_res.is_error);
    try testing.expectEqualStrings("docs=false,remote=false,read=true", none_res.text);

    const wrap_res = t.made.call(restricted_ctx, t.dir.arena(), "wrapper", "{}");
    try testing.expect(!wrap_res.is_error);
    try testing.expectEqualStrings("wrapped:base", wrap_res.text);

    const repl_res = t.made.call(restricted_ctx, t.dir.arena(), "documents__search", "{}");
    try testing.expect(!repl_res.is_error);
    try testing.expectEqualStrings("replaced:base", repl_res.text);

    var partial_ctx = t.dir.context();
    partial_ctx.runtime = .{
        .tools = .{ .registry = &t.made, .policy = .{ .allow = &.{ "probe", "documents__search", "remote__ping" } } },
    };
    const some_res = t.made.call(partial_ctx, t.dir.arena(), "probe", "{}");
    try testing.expect(!some_res.is_error);
    try testing.expectEqualStrings("docs=true,remote=true,read=false,search=true,list=false,ping=true", some_res.text);
}

test "jig.tool extends inherits all omitted fields, supports derived names, and rejects unknown base" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        const arena = t.dir.arena();
        const path = try t.dir.write("note.txt", "hello\n");

        try t.builder.register(tools.agent.spawn_tool);
        try t.builder.register(.{
            .name = "svc__run",
            .description = "Run in service.",
            .parameters_json = "{\"type\":\"object\",\"properties\":{\"code\":{\"type\":\"string\"}}}",
            .prompt = &.{"Service rule."},
            .annotations = .{ .read_only = true, .idempotent = true, .title = "Run" },
            .visibility = .lua,
            .background = false,
            .namespace_description = "Service summary.",
            .execute = struct {
                fn run(_: *const tools.Tool, _: tools.Context, a: Allocator, args: []const u8) tools.Result {
                    return tools.plainResult(a, args, false);
                }
            }.run,
        });

        try t.builder.register(.{
            .name = "steps",
            .description = "Two steps.",
            .parameters_json = "{}",
            .advance = struct {
                fn run(
                    _: *const tools.Tool,
                    _: tools.Context,
                    a: Allocator,
                    _: []const u8,
                    saved: ?[]const u8,
                ) tools.Result {
                    const state = saved orelse return tools.continueWith(a, .{ .n = 1 });
                    return tools.plainResult(a, state, false);
                }
            }.run,
        });

        try t.loadClean(
            \\jig.tool { name = "more_steps", extends = "steps" }
            \\-- Extend MCP-like tool in place, overriding only rendercall (no name/execute/description/parameters).
            \\jig.tool {
            \\  extends = "svc.run",
            \\  rendercall = function(_, args) return "run:" .. (args.code or "") end,
            \\}
            \\-- Extend built-in read with a new name and omit execute, overriding renderresult.
            \\jig.tool {
            \\  name = "tagged_read",
            \\  extends = "read",
            \\  renderresult = function(_, res) return "tagged", res.text end,
            \\}
            \\-- Extend built-in agent in place without touching prompt: inherits prompt_for and background.
            \\jig.tool {
            \\  extends = "agent.spawn",
            \\  description = "Custom agent.",
            \\}
            \\jig.tool {
            \\  name = "dyn_base",
            \\  prompt = function(ctx) return { ctx.tools.lua and "has-lua" or "no-lua" } end,
            \\  advance = function(_, args) return "base:" .. (args.x or "") end,
            \\}
            \\jig.tool {
            \\  name = "dyn_inherit",
            \\  extends = "dyn_base",
            \\}
            \\jig.tool {
            \\  name = "dyn_override",
            \\  extends = "dyn_base",
            \\  prompt = { "Static override." },
            \\}
            \\assert(type(jig.tools.dyn_inherit.prompt) == "function")
            \\assert(type(jig.tools.dyn_override.prompt) == "table")
            \\-- Derived name calling ctx.tools.<base>.execute runs base directly.
            \\jig.tool {
            \\  name = "derived_read",
            \\  extends = "read",
            \\  advance = function(ctx, args)
            \\    ctx.output("DERIVED:")
            \\    return ctx.tools.read.execute(args)
            \\  end,
            \\}
        );

        const made = t.builder.registry();

        const svc = made.find("svc__run").?;
        try testing.expectEqualStrings("Run in service.", svc.description);
        try testing.expectEqual(tools.Visibility.lua, svc.visibility);
        try testing.expect(!svc.background);
        try testing.expectEqualStrings("Service summary.", svc.namespace_description.?);
        try testing.expectEqual(@as(?bool, true), svc.annotations.read_only);
        try testing.expectEqual(@as(?bool, true), svc.annotations.idempotent);
        try testing.expectEqualStrings("Run", svc.annotations.title.?);
        const svc_res = t.call("svc__run", "{\"code\":\"1+1\"}");
        try testing.expect(!svc_res.is_error);
        try testing.expectEqualStrings("{\"code\":\"1+1\"}", svc_res.text);
        const svc_call = (try made.renderCall(arena, .{}, "svc__run", "{\"code\":\"1+1\"}")).?;
        try testing.expectEqualStrings("run:1+1", try tools.content.plain(arena, svc_call.summary));

        const read_args = try arena.print("{{\"path\":\"{s}\"}}", .{path});
        const tagged_res = t.call("tagged_read", read_args);
        try testing.expect(!tagged_res.is_error);
        try testing.expectEqualStrings("tagged", try tools.content.plain(arena, tagged_res.summary));
        try testing.expectEqualStrings("1│ hello\n", tagged_res.text);
        const tagged_call = (try made.renderCall(arena, .{ .cwd = t.dir.root }, "tagged_read", read_args)).?;
        try testing.expectEqualStrings("note.txt", try tools.content.plain(arena, tagged_call.summary));

        const derived_res = t.call("derived_read", read_args);
        try testing.expect(!derived_res.is_error);
        try testing.expectEqualStrings("DERIVED:1│ hello\n", derived_res.text);

        const ext_agent = made.find("agent__spawn").?;
        try testing.expectEqualStrings("Custom agent.", ext_agent.description);
        try testing.expect(ext_agent.background);
        const ext_agent_model = try ext_agent.definition(arena);
        try testing.expect(std.mem.find(u8, ext_agent_model.parameters_json, "background") == null);
        try testing.expect(std.mem.find(u8, ext_agent_model.lua_parameters_json, "\"default\":true") == null);
        try testing.expect(ext_agent.prompt_for != null);
        var offered: tools.Set = .empty;
        try offered.put(arena, "agent__spawn", try ext_agent.definition(arena));
        try offered.put(arena, "lua", .{ .description = "Lua", .parameters_json = "{}", .visibility = .direct });
        const agent_lines = try ext_agent.prompt_for.?(ext_agent, arena, ext_agent.prompt, offered);
        try testing.expectEqualStrings(tools.agent.lua_guideline, agent_lines[agent_lines.len - 1]);

        try testing.expectEqualStrings("{\"n\":1}", t.call("more_steps", "{}").text);

        const dyn_inherit = made.find("dyn_inherit").?;
        const dyn_lines = try dyn_inherit.prompt_for.?(dyn_inherit, arena, dyn_inherit.prompt, offered);
        try testing.expectEqual(@as(usize, 1), dyn_lines.len);
        try testing.expectEqualStrings("has-lua", dyn_lines[0]);
        try testing.expectEqualStrings("base:ok", t.call("dyn_inherit", "{\"x\":\"ok\"}").text);
        const dyn_override = made.find("dyn_override").?;
        try testing.expectEqual(@as(?@TypeOf(dyn_override.prompt_for.?), null), dyn_override.prompt_for);
        try testing.expectEqualStrings("Static override.", dyn_override.prompt[0]);

        try t.load("jig.tool { extends = 'nope' }");
        try testing.expectEqualStrings("init.lua:1: jig.tool: unknown tool 'nope'", t.lastNotice());
        try testing.expectEqual(@as(?*const tools.Tool, null), t.builder.registry().find("nope"));
    }
}

const FixedUsage = struct {
    status: ui_status.Status = .{ .model = "", .cwd = "" },

    fn fill(ctx: *anyopaque, _: Allocator, status: *ui_status.Status) Allocator.Error!void {
        const self: *FixedUsage = @ptrCast(@alignCast(ctx));
        status.usage = self.status.usage;
        status.cost = self.status.cost;
        status.models = self.status.models;
        status.context = self.status.context;
    }
};

test "jig.usage reports session and per-model metrics and zeros before core runs" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        try t.loadClean(
            \\local usage, err = jig.usage()
            \\assert(usage == nil and err == "no active session")
        );

        var fixed: FixedUsage = .{};
        const Fixed = struct {
            fn fill(
                ctx: *anyopaque,
                arena: Allocator,
                _: ?[]const u8,
                status: *ui_status.Status,
                _: bool,
            ) Allocator.Error!bool {
                try FixedUsage.fill(ctx, arena, status);
                return true;
            }
        };
        t.host.core = .{ .ctx = &fixed, .fill_usage = Fixed.fill };
        try t.loadClean("assert(jig.usage().input == 0 and jig.usage().context == nil)");
        fixed.status.usage = .{ .input = 20, .output = 400, .cache_read = 75, .cache_write = 5 };
        fixed.status.cost = .{ .usd = 0.5, .unpriced = 1 };
        fixed.status.models = &.{
            .{
                .name = "p/priced",
                .usage = .{ .input = 20, .output = 300, .cache_read = 75, .cache_write = 5 },
                .cost = 0.5,
            },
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
}

test "callbacks receive context with time, cwd, session and model" {
    var t: TestHost = undefined;
    try t.init(testing.io, .{});
    defer t.deinit();
    t.host.cwd = "/start";
    try t.loadClean(
        \\seen = {}
        \\local function see(name, ctx)
        \\  seen[name] = string.format("%s %s %s %s %s", ctx.cwd, ctx.session, ctx.now > 1.7e9, ctx.model, ctx.thinking)
        \\end
        \\jig.on("step_start", function(ctx) see("step_start", ctx) end)
        \\jig.on("step_end", function(ctx) see("step_end", ctx) end)
        \\jig.on("tool_call", function(ctx) see("tool_call", ctx) end)
        \\jig.on("tool_result", function(ctx) see("tool_result", ctx) end)
        \\jig.on("turn_start", function(ctx) see("turn_start", ctx) end)
        \\jig.on("before_turn_end", function(ctx) see("before_turn_end", ctx) end)
        \\jig.on("turn_end", function(ctx) see("turn_end", ctx) end)
        \\jig.tool {
        \\  name = "clock",
        \\  advance = function(ctx) see("execute", ctx) return "ok" end,
        \\  renderresult = function(ctx, result) see("renderresult", ctx) return result.output end,
        \\}
    );
    // A run has its own model, such as the model of a child agent.
    const run: tools.Context.Metadata = .{ .session = "s1", .agent_id = "s1", .cwd = "/work", .model = "local/small" };
    t.dir.metadata = run;
    try testing.expectEqualStrings("ok", t.callAsModel("clock", "{}").text);
    _ = t.made.stepStart(t.dir.arena(), .{ .sections = &.{}, .run = run }, null);
    t.made.stepEnd(run, null);
    t.made.turnStart(run, null, null);
    var returned: std.ArrayList([]const u8) = .empty;
    try t.made.beforeTurnEnd(t.dir.arena(), run, null, null, &returned);
    t.made.turnEnd(run, null);
    try t.host.vm.run(
        \\for _, name in ipairs({ "step_start", "step_end", "tool_call", "tool_result", "execute" }) do
        \\  assert(seen[name] == "/work s1 true local/small nil", name .. ": " .. tostring(seen[name]))
        \\end
        \\for _, name in ipairs({ "turn_start", "before_turn_end", "turn_end" }) do
        \\  assert(seen[name] == "/work s1 true local/small nil", name .. ": " .. tostring(seen[name]))
        \\end
        \\assert(seen.renderresult == "/work s1 true nil nil", tostring(seen.renderresult))
    , "=test");
}

test "ctx.fs and ctx.exec start at ctx.cwd while jig.fs starts at the core's directory" {
    var t: TestHost = undefined;
    try t.init(testing.io, .{});
    defer t.deinit();
    t.host.cwd = t.dir.root;
    const arena = t.dir.arena();
    try t.loadClean(
        \\assert(jig.fs.mkdir("agent"))
        \\assert(jig.fs.write("agent/x", "agent"))
        \\assert(jig.fs.write("x", "core"))
        \\jig.tool { name = "look", advance = function(ctx)
        \\  local dir = ctx.exec({ "pwd" }).stdout:match("([^/]*)\n$")
        \\  return table.concat({ ctx.fs.read("x"), jig.fs.read("x"), dir }, " ")
        \\end }
        \\jig.action { name = "demo.look", label = "Look", execute = function(ctx)
        \\  seen = ctx.fs.read("x")
        \\end }
    );
    t.dir.metadata = .{ .cwd = try Io.Dir.path.join(arena, &.{ t.dir.root, "agent" }) };
    try testing.expectEqualStrings("agent core agent", t.call("look", "{}").text);
    const caller = t.host.caller();
    try callAction(&t, caller.lookup.?(caller.ctx, "demo.look").?, "");
    try t.loadClean("assert(seen == 'core', seen)");
}

test "ctx.agent is a copy of the agent of the call" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        try t.loadClean(
            \\jig.tool {
            \\  name = "who",
            \\  advance = function(ctx)
            \\    local a = ctx.agent
            \\    local text = table.concat({ a.name, a.description, a.tools[1], a.model, a.thinking }, " ")
            \\    a.name = "changed"
            \\    return text .. " " .. tostring(a.tools[2])
            \\  end,
            \\}
            \\jig.tool { name = "none", advance = function(ctx) return tostring(ctx.agent) end }
            \\jig.tool {
            \\  name = "ids",
            \\  advance = function(ctx) return ctx.agent.id .. " " .. tostring(ctx.agent.parent) end,
            \\}
            \\jig.tool {
            \\  name = "removed",
            \\  advance = function(ctx) return tostring(ctx.agent.tools) .. " " .. table.concat(ctx.agent.without,
            \\    ",") end,
            \\}
        );
        try testing.expectEqualStrings("nil", t.call("none", "{}").text);
        const agent: agents.Definition = .{
            .name = "reviewer",
            .description = "Reviews.",
            .tools = &.{"read"},
            .model = "a/b",
            .thinking = .high,
        };
        t.dir.metadata = .{ .agent = &agent, .agent_id = "s1" };
        try testing.expectEqualStrings("reviewer Reviews. read a/b high nil", t.call("who", "{}").text);
        try testing.expectEqualStrings("reviewer Reviews. read a/b high nil", t.call("who", "{}").text);

        t.dir.metadata = .{ .agent = &agent, .agent_id = "2", .parent = "1" };
        try testing.expectEqualStrings("2 1", t.call("ids", "{}").text);
        t.dir.metadata = .{ .agent = &agent, .agent_id = "s1" };
        try testing.expectEqualStrings("s1 nil", t.call("ids", "{}").text);

        const scout: agents.Definition = .{
            .name = "scout",
            .description = "Looks.",
            .without = &.{ "bash", "agent" },
        };
        t.dir.metadata = .{ .agent = &scout, .agent_id = "s1" };
        try testing.expectEqualStrings("nil bash,agent", t.call("removed", "{}").text);
    }
}

test "custom events run namespaced handlers in order, isolate errors, yield, and respect ctx" {
    var t: TestHost = undefined;
    try t.init(testing.io, .{});
    defer t.deinit();
    var notices: Notices = .{};
    defer notices.deinit();
    t.host.sink = notices.sink();
    defer t.host.sink = null;

    try t.loadClean(
        \\-- Built-in typo and removed "project" built-in are rejected.
        \\assert(not pcall(jig.on, "step_strat", function() end))
        \\assert(not pcall(jig.on, "project", function() end))
        \\-- Malformed or reserved extension event names are rejected.
        \\for _, bad in ipairs({ "jig.foo", ".foo", "foo.", "a.b.c", "Foo.bar", "foo.Bar", "1a.b", "a.1b", "a-b.c" }) do
        \\  assert(not pcall(jig.on, bad, function() end), "should reject: " .. bad)
        \\end
        \\-- Invalid emit arguments are rejected.
        \\for _, pair in ipairs({
        \\  { "jig", "foo" }, { "a.b", "c" }, { "a", "b.c" }, { "", "b" }, { "a", "" },
        \\  { "Bad", "ok" }, { "ok", "Bad" },
        \\}) do
        \\  assert(not pcall(jig.emit, pair[1], pair[2]), "should reject emit: " .. pair[1] .. "/" .. pair[2])
        \\end
        \\assert(not pcall(jig.emit, "demo", "run", 123))
        \\
        \\-- Unhandled event returns event (or empty table when omitted).
        \\local empty = jig.emit("demo", "nobody")
        \\assert(type(empty) == "table" and next(empty) == nil)
        \\local given = { a = 1 }
        \\assert(jig.emit("demo", "nobody", given) == given and given.a == 1)
        \\
        \\order = {}
        \\jig.on("demo.pipe", function(ctx, event)
        \\  table.insert(order, "first:" .. ctx.cwd)
        \\  event.steps = event.steps or {}
        \\  table.insert(event.steps, "one")
        \\  return "ignored"
        \\end)
        \\jig.on("demo.pipe", function(_, event)
        \\  table.insert(order, "broken")
        \\  error("boom", 0)
        \\end)
        \\jig.on("demo.pipe", function(_, event)
        \\  -- Yielding inside a custom event handler must work.
        \\  local res = jig.exec({ "true" })
        \\  assert(res and res.ok)
        \\  table.insert(order, "third")
        \\  table.insert(event.steps, "three")
        \\end)
        \\
        \\-- Nested emit works; runaway recursion fails cleanly.
        \\jig.on("demo.outer", function(ctx, event)
        \\  local inner = ctx.emit("demo", "inner", { n = event.n + 1 })
        \\  event.out = inner.n
        \\end)
        \\jig.on("demo.inner", function(_, event) event.n = event.n * 10 end)
        \\jig.on("demo.loop", function(_, event)
        \\  local ok, err = pcall(jig.emit, "demo", "loop", event)
        \\  if not ok then event.loop_err = err end
        \\end)
        \\
        \\-- ctx.emit forwards the caller's agent ctx.
        \\saw_ctx = {}
        \\jig.on("demo.agent", function(ctx, event)
        \\  saw_ctx.cwd = ctx.cwd
        \\  saw_ctx.session = ctx.session
        \\  saw_ctx.model = ctx.model
        \\  event.tag = ctx.session .. ":" .. ctx.model
        \\end)
        \\jig.tool {
        \\  name = "fire",
        \\  advance = function(ctx)
        \\    local ev = ctx.emit("demo", "agent", {})
        \\    return ev.tag
        \\  end,
        \\}
    );

    try t.host.freezeRegistration();
    try t.host.vm.run(
        \\assert(not pcall(jig.on, "demo.late", function() end))
    , "=test");

    // Emit from a yieldable LuaActor request (via loadSource).
    try t.loadClean(
        \\local ev = jig.emit("demo", "pipe", { steps = {} })
        \\assert(table.concat(ev.steps, ",") == "one,three", table.concat(ev.steps, ","))
        \\assert(#order == 3 and order[2] == "broken" and order[3] == "third")
        \\local nested = jig.emit("demo", "outer", { n = 3 })
        \\assert(nested.out == 40, tostring(nested.out))
        \\local looped = jig.emit("demo", "loop", {})
        \\assert(type(looped.loop_err) == "string" and looped.loop_err:find("nested too deep", 1, true),
        \\  tostring(looped.loop_err))
    );
    try testing.expectEqual(1, notices.lines.items.len);
    try testing.expect(std.mem.find(u8, notices.lines.items[0].text, "failed in demo.pipe: boom") != null);

    // ctx.emit inside a tool forwards the tool's ctx.
    t.dir.metadata = .{ .session = "s9", .agent_id = "s9", .cwd = "/work/sub", .model = "local/fast" };
    try testing.expectEqualStrings("s9:local/fast", t.call("fire", "{}").text);
    try t.host.vm.run(
        \\assert(saw_ctx.cwd == "/work/sub" and saw_ctx.session == "s9" and saw_ctx.model == "local/fast")
    , "=test");
}

test "custom event emit propagates hook timeouts instead of swallowing them" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        var notices: Notices = .{};
        defer notices.deinit();
        t.host.sink = notices.sink();
        defer t.host.sink = null;

        var abort: Latch = .{};

        try t.loadClean(
            \\ran_after = false
            \\jig.on("demo.stop", function() while true do end end)
            \\jig.on("demo.stop", function() ran_after = true end)
            \\jig.on("turn_start", function(ctx) ctx.emit("demo", "stop") end)
        );
        const made = t.builder.registry();
        abort.set(io);
        made.turnStart(.{}, &abort, notices.sink());
        try t.host.vm.run("assert(not ran_after)", "=test");
    }
}

test "jig.converter matches MIME types, supports data/path/string/fallthrough, and validates specs" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        var notices: Notices = .{};
        defer notices.deinit();
        const out_path = try t.dir.write("rendered.png", "\x89PNG\r\n\x1a\nfrom-path");

        var script: std.ArrayList(u8) = .empty;
        defer script.deinit(testing.allocator);
        try script.print(testing.allocator,
            \\called = 0
            \\jig.converter {{
            \\  from = "text/html",
            \\  to = "image/png",
            \\  convert = function(_, input)
            \\    called = called + 1
            \\    if input.data == "skip" then return nil end
            \\    return "\137PNG\r\n\26\nfrom-string"
            \\  end,
            \\}}
            \\jig.converter {{
            \\  from = {{ "text/html", "image/svg+xml" }},
            \\  to = "image/png",
            \\  convert = function(_, input)
            \\    called = called + 1
            \\    if input.mime == "text/html" then
            \\      return {{ data = "\137PNG\r\n\26\nfallback-data" }}
            \\    end
            \\    return {{ path = "{s}" }}
            \\  end,
            \\}}
            \\jig.converter {{
            \\  from = "image/*",
            \\  to = "text/markdown",
            \\  convert = function()
            \\    called = called + 100
            \\    return "should-not-run"
            \\  end,
            \\}}
        , .{out_path});
        try t.loadClean(script.items);
        const made = t.builder.registry();
        const accept_png = [_][]const u8{"image/png"};
        try testing.expect(made.hasConverter(.{ .mime = "text/html" }, &accept_png));
        try testing.expect(made.hasConverter(.{ .mime = "image/svg+xml" }, &accept_png));
        try testing.expect(!made.hasConverter(.{ .mime = "image/png" }, &accept_png));
        try testing.expect(!made.hasConverter(.{ .mime = "text/plain" }, &accept_png));

        var abort: Latch = .{};
        const arena = t.dir.arena();
        const html_res = firstConversion(
            made,
            arena,
            .{},
            .{ .source = .{ .mime = "text/html" }, .data = "<h1>Hi</h1>" },
            &accept_png,
            &abort,
            notices.sink(),
        ).?;
        try testing.expectEqualStrings("image/png", html_res.mime);
        try testing.expectEqualStrings("\x89PNG\r\n\x1a\nfrom-string", html_res.data);

        const fallback_res = firstConversion(
            made,
            arena,
            .{},
            .{ .source = .{ .mime = "text/html" }, .data = "skip" },
            &accept_png,
            &abort,
            notices.sink(),
        ).?;
        try testing.expectEqualStrings("image/png", fallback_res.mime);
        try testing.expectEqualStrings("\x89PNG\r\n\x1a\nfallback-data", fallback_res.data);

        const svg_res = firstConversion(
            made,
            arena,
            .{},
            .{ .source = .{ .mime = "image/svg+xml" }, .data = "<svg/>" },
            &accept_png,
            &abort,
            notices.sink(),
        ).?;
        try testing.expectEqualStrings("image/png", svg_res.mime);
        try testing.expectEqualStrings(out_path, svg_res.path.?);

        try testing.expectEqual(
            null,
            firstConversion(
                made,
                arena,
                .{},
                .{ .source = .{ .mime = "text/plain" }, .data = "hi" },
                &accept_png,
                &abort,
                notices.sink(),
            ),
        );
        try t.loadClean("assert(called == 4)");

        try t.loadClean(
            \\local ok1, e1 = pcall(jig.converter, { from = "text/html", to = "image/*", convert = function() end })
            \\assert(not ok1 and e1:find("valid concrete MIME type", 1, true))
            \\local ok3, e3 = pcall(jig.converter, { from = "text/html", to = "image/png", convert = 1 })
            \\assert(not ok3 and e3:find("convert must be a function", 1, true))
        );
    }
}

test "jig.converter matches the language of a fenced code block without regard to case" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        var notices: Notices = .{};
        defer notices.deinit();
        try t.loadClean(
            \\inputs = {}
            \\jig.converter {
            \\  from = { lang = "Dot" },
            \\  to = "image/svg+xml",
            \\  convert = function(_, input)
            \\    inputs[#inputs + 1] = input
            \\    return nil
            \\  end,
            \\}
            \\jig.converter {
            \\  from = { lang = { "dot", "graphviz" }, mime = "text/vnd.graphviz" },
            \\  to = "image/svg+xml",
            \\  convert = function(_, input)
            \\    inputs[#inputs + 1] = input
            \\    return "<svg/>"
            \\  end,
            \\}
        );
        const made = t.builder.registry();
        const accept_svg = [_][]const u8{"image/svg+xml"};
        try testing.expect(made.hasConverter(.{ .lang = "GraphViz" }, &accept_svg));
        try testing.expect(made.hasConverter(.{ .mime = "text/vnd.graphviz" }, &accept_svg));
        try testing.expect(!made.hasConverter(.{ .lang = "dot" }, &.{"image/png"}));
        try testing.expect(!made.hasConverter(.{ .lang = "d2" }, &.{}));
        try testing.expect(!made.hasConverter(.{ .mime = "dot" }, &.{}));
        try testing.expect(!made.hasConverter(.{ .lang = "text/vnd.graphviz" }, &.{}));

        var abort: Latch = .{};
        const arena = t.dir.arena();
        const from_block = firstConversion(made, arena, .{}, .{
            .source = .{ .lang = "DOT" },
            .data = "digraph {}",
            .options = "{\"colors\":[\"#fff\"],\"scale\":2}",
            .ui = "web",
        }, &accept_svg, &abort, notices.sink()).?;
        try testing.expectEqualStrings("image/svg+xml", from_block.mime);
        try testing.expectEqualStrings("<svg/>", from_block.data);
        _ = firstConversion(made, arena, .{}, .{
            .source = .{ .mime = "text/vnd.graphviz" },
            .data = "graph {}",
        }, &accept_svg, &abort, notices.sink()).?;
        try t.loadClean(
            \\assert(#inputs == 3, #inputs)
            \\for i = 1, 2 do
            \\  local input = inputs[i]
            \\  assert(input.lang == "dot" and input.mime == nil, input.lang)
            \\  assert(input.data == "digraph {}" and input.to == "image/svg+xml")
            \\  assert(input.ui == "web")
            \\  assert(input.options.scale == 2 and input.options.colors[1] == "#fff")
            \\end
            \\local input = inputs[3]
            \\assert(input.mime == "text/vnd.graphviz" and input.lang == nil)
            \\assert(input.options == nil and input.ui == nil)
        );
    }
}

/// The output of the first converter that returns one.
fn firstConversion(
    reg: registry.Registry,
    arena: Allocator,
    about: tools.Context.Metadata,
    request: registry.Converter.Request,
    accept: []const []const u8,
    abort: *const Latch,
    sink: tools.Notify,
) ?registry.Converter.Output {
    for (reg.converters) |*entry| {
        const run = registry.Registry.runConverter;
        const output = run(entry, arena, about, request, accept, abort, sink) catch return null;
        if (output) |made| return made;
    }
    return null;
}

test "a converter fails with a notice when the options are invalid JSON" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        try t.loadClean(
            \\jig.converter {
            \\  from = { lang = "dot" },
            \\  to = "image/svg+xml",
            \\  convert = function() return "<svg/>" end,
            \\}
        );
        const made = t.builder.registry();
        for ([_][]const u8{ "", "{", "{\"a\":1,\"a\":2}" }) |options| {
            var notices: Notices = .{};
            defer notices.deinit();
            var abort: Latch = .{};
            try testing.expectEqual(null, firstConversion(made, t.dir.arena(), .{}, .{
                .source = .{ .lang = "dot" },
                .data = "digraph {}",
                .options = options,
            }, &.{}, &abort, notices.sink()));
            try testing.expectEqual(1, notices.lines.items.len);
            const notice = notices.lines.items[0].text;
            try testing.expect(std.mem.find(u8, notice, "converter: options are not valid JSON") != null);
        }
    }
}

test "an unknown field in a tool, an action, a converter or a notice is an error" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        try t.loadClean(
            \\local function nothing() end
            \\local function action(param)
            \\  return { name = "demo.x", label = "x", params = { param }, execute = nothing }
            \\end
            \\for _, case in ipairs {
            \\  { jig.tool, { name = "x", descripton = "d", advance = nothing }, "jig.tool: unknown field descripton" },
            \\  { jig.action, { name = "demo.x", lable = "x", execute = nothing }, "jig.action: unknown field lable" },
            \\  { jig.action, action { name = "a", kind = "text" }, "jig.action: params[1]: unknown field kind" },
            \\  { jig.action, action { name = "a", options = { { label = "x", detial = "d" } } },
            \\    "jig.action: params[1].options[1]: unknown field detial" },
            \\  { jig.action, action { name = "a", options = { "x" }, selected = 2 },
            \\    "jig.action: params[1]: selected is out of range" },
            \\  { jig.converter, { from = "a/b", to = "c/d", convert = nothing, form = 1 },
            \\    "jig.converter: unknown field form" },
            \\  { function(options) jig.notify("x", options) end, { alert = { body = "x", titel = "y" } },
            \\    "jig.notify: alert: unknown field titel" },
            \\} do
            \\  local ok, err = pcall(case[1], case[2])
            \\  assert(not ok and err:find(case[3], 1, true), tostring(err) .. " / " .. case[3])
            \\end
        );
    }
}

test "jig.converter validates from" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        try t.loadClean(
            \\local function register(from)
            \\  return pcall(jig.converter, { from = from, to = "image/png", convert = function() end })
            \\end
            \\for _, from in ipairs {
            \\  "image/svg+xml", "image/*", "*/*", { "text/html", "image/*" },
            \\  { mime = "text/html" }, { mime = { "text/html", "image/*" } },
            \\  { lang = "d2" }, { lang = { "dot", "graphviz" } }, { lang = "c++", mime = "text/x-c++" },
            \\} do
            \\  local ok, err = register(from)
            \\  assert(ok, err)
            \\end
            \\for _, case in ipairs {
            \\  { nil, "from is required" },
            \\  { 1, "from must be a string or a table" },
            \\  { {}, "from: mime or lang is required" },
            \\  { "", "from: invalid MIME type or pattern ''" },
            \\  { "html", "from: invalid MIME type or pattern 'html'" },
            \\  { "*/png", "from: invalid MIME type or pattern '*/png'" },
            \\  { { "text/html", "html" }, "from[2]: invalid MIME type or pattern 'html'" },
            \\  { { "text/html", 1 }, "from[2] must be a string" },
            \\  { { "text/html", nil, "image/png" }, "from must be a list without names or gaps" },
            \\  { { "text/html", lang = "dot" }, "from must be a list without names or gaps" },
            \\  { { language = "dot" }, "from: unknown field language" },
            \\  { { mime = "html" }, "from.mime: invalid MIME type or pattern 'html'" },
            \\  { { mime = {} }, "from: mime must not be empty" },
            \\  { { lang = {} }, "from: lang must not be empty" },
            \\  { { lang = 1 }, "from.lang must be a string" },
            \\  { { lang = { "dot", 1 } }, "from.lang[2] must be a string" },
            \\  { { lang = { name = "dot" } }, "from.lang must be a list without names or gaps" },
            \\  { { lang = "" }, "from.lang: invalid language ''" },
            \\  { { lang = "a/b" }, "from.lang: invalid language 'a/b'" },
            \\  { { lang = "a b" }, "from.lang: invalid language 'a b'" },
            \\  { { lang = "a\nb" }, "from.lang: invalid language" },
            \\} do
            \\  local ok, err = register(case[1])
            \\  assert(not ok and err:find(case[2], 1, true), tostring(err) .. " / " .. case[2])
            \\end
        );
    }
}

test "the example project extension finds the main workspace of jj" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        const arena = t.dir.arena();
        try t.host.setModuleDirs(&.{"examples"});
        try t.loadClean("project = require('hooks.project')");

        _ = try t.dir.write("main/.jj/repo/store", "");
        _ = try t.dir.write("main/src/deep/file", "");
        _ = try t.dir.write("workspace/.jj/repo", "../../main/.jj/repo\n");
        _ = try t.dir.write("absolute/.jj/repo", try t.dir.path("main/.jj/repo"));
        const main = try t.dir.path("main");
        const cases = [_][]const u8{
            try t.dir.path("main"),
            try t.dir.path("main/src/deep"),
            try t.dir.path("workspace"),
            try t.dir.path("absolute"),
        };
        for (cases) |dir| {
            const script = try arena.print(
                "assert(project.resolve({f}) == {f}, project.resolve({f}))",
                .{ std.json.fmt(dir, .{}), std.json.fmt(main, .{}), std.json.fmt(dir, .{}) },
            );
            try t.loadClean(script);
        }
    }
}

test "the example project extension finds the main worktree of git" {
    var t: TestHost = undefined;
    try t.init(testing.io, .{});
    defer t.deinit();
    try t.host.setModuleDirs(&.{"examples"});
    try t.loadClean("project = require('hooks.project')");
    const state = t.host.vm.state;
    try t.loadClean(
        \\local function git(...)
        \\  local result = jig.exec(
        \\    { "git", "-c", "commit.gpgsign=false", "-c", "user.name=t", "-c", "user.email=t@t", ... },
        \\    { env = { GIT_DIR = false, GIT_WORK_TREE = false, GIT_COMMON_DIR = false } }
        \\  )
        \\  return result and result.ok
        \\end
        \\base = jig.fs.realpath(assert(jig.fs.tempdir()))
        \\assert(jig.fs.mkdir(base .. "/plain"))
        \\assert(project.resolve(base .. "/plain") == base .. "/plain", project.resolve(base .. "/plain"))
        \\has_git = git("--version") and git("init", "-q", base .. "/repo")
        \\  and git("-C", base .. "/repo", "commit", "-q", "--allow-empty", "-m", "first")
        \\  and git("-C", base .. "/repo", "worktree", "add", "-q", base .. "/tree")
    );
    defer t.host.vm.run("jig.fs.remove(base, { recursive = true })", "=test") catch {};
    _ = c.lua_getglobal(state, "has_git");
    const has_git = c.lua_toboolean(state, -1) != 0;
    c.lua_settop(state, 0);
    if (!has_git) return error.SkipZigTest;
    try t.loadClean(
        \\assert(project.resolve(base .. "/tree") == base .. "/repo", project.resolve(base .. "/tree"))
        \\assert(project.resolve(base .. "/repo") == base .. "/repo", project.resolve(base .. "/repo"))
    );
}

test "a change_directory hook gets the old and new directory and the ctx of the agent that moved" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        try t.loadClean(
            \\moves = {}
            \\jig.on("change_directory", function(ctx, event)
            \\  moves[#moves + 1] = table.concat({ ctx.agent.id, ctx.cwd, event.old, event.new }, " ")
            \\end)
            \\jig.on("change_directory", function() error("broken", 0) end)
        );
        t.made = t.builder.registry();
        const agent: agents.Definition = .{ .name = "scout", .description = "Looks." };
        const run: tools.Context.Metadata = .{ .agent = &agent, .agent_id = "2", .parent = "1", .cwd = "/new" };
        t.made.changeDirectory(run, .{ .old = "/old", .new = "/new" }, null, null);
        try t.host.vm.run(
            \\assert(#moves == 1, #moves)
            \\assert(moves[1] == "2 /new /old /new", moves[1])
        , "=test");
    }
}

const FakeActor = struct {
    hints: []const ui_status.Hint = &.{},
    calls: []const Core.RunningCall = &.{},
    triggered: std.ArrayList(u8) = .empty,
    listed: std.ArrayList(u8) = .empty,

    fn coreHooks(self: *FakeActor) Host.CoreHooks {
        return .{
            .ctx = self,
            .list_actions = list,
            .trigger_action = trigger,
            .list_calls = listCalls,
            .trigger_call = triggerCall,
        };
    }

    fn listCalls(ctx: *anyopaque, arena: Allocator, agent: []const u8) Allocator.Error![]const Core.RunningCall {
        const self: *FakeActor = @ptrCast(@alignCast(ctx));
        try self.listed.print(testing.allocator, "{s};", .{agent});
        return arena.dupe(Core.RunningCall, self.calls);
    }

    fn triggerCall(ctx: *anyopaque, agent: []const u8, call_id: []const u8, name: []const u8) bool {
        const self: *FakeActor = @ptrCast(@alignCast(ctx));
        for (self.calls) |call| {
            if (!std.mem.eql(u8, call.id, call_id)) continue;
            for (call.actions) |action| {
                if (!std.mem.eql(u8, action.name, name)) continue;
                // ziglint-ignore: Z026
                self.triggered.print(testing.allocator, "{s} {s} {s};", .{ agent, call_id, name }) catch {};
                return true;
            }
        }
        return false;
    }

    fn list(ctx: *anyopaque, arena: Allocator, agent: []const u8) Allocator.Error![]const ui_status.Hint {
        const self: *FakeActor = @ptrCast(@alignCast(ctx));
        try self.listed.print(testing.allocator, "{s};", .{agent});
        return arena.dupe(ui_status.Hint, self.hints);
    }

    fn trigger(ctx: *anyopaque, agent: []const u8, name: []const u8) bool {
        const self: *FakeActor = @ptrCast(@alignCast(ctx));
        for (self.hints) |hint| {
            if (!std.mem.eql(u8, hint.name, name)) continue;
            // ziglint-ignore: Z026
            self.triggered.print(testing.allocator, "{s} {s};", .{ agent, name }) catch {};
            return true;
        }
        return false;
    }
};

test "jig.vars gets, sets, lists, and marks persisted values" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();

        try t.load(
            \\jig.vars.set("branch", "main")
            \\jig.vars.set("project", "/repo", { persist = true })
            \\jig.vars.set("status", { "ok", { "!", { role = "warning" } } })
            \\jig.vars.set("count", 1)
            \\jig.vars.set("count", nil)
            \\assert(jig.vars.get("branch") == "main" and jig.vars.get("count") == nil)
            \\local all = jig.vars.list()
            \\assert(all.branch == "main" and all.project == "/repo" and all.count == nil)
        );
        const all = try t.host.vars.snapshot(testing.allocator);
        defer testing.allocator.free(all);
        try testing.expectEqualStrings(
            "{\"branch\":\"main\",\"project\":\"/repo\",\"status\":[\"ok\",[\"!\",{\"role\":\"warning\"}]]}",
            all,
        );
        const persisted = try t.host.vars.persistedChanges(testing.allocator);
        defer Vars.PersistedChange.deinitSlice(testing.allocator, persisted);
        try testing.expectEqual(@as(usize, 1), persisted.len);
        try testing.expectEqualStrings("project", persisted[0].name);
        try testing.expectEqualStrings("\"/repo\"", persisted[0].json.?);

        const wrong = [_]struct { []const u8, []const u8 }{
            .{ "jig.vars.get(1)", "jig.vars.get: name must be a string" },
            .{ "jig.vars.set(1, 'x')", "jig.vars.set: name must be a string" },
            .{ "jig.vars.set('f', print)", "jig.vars.set: a function, a thread or a userdata has no JSON form" },
            .{ "jig.vars.set('a', 1, 'bad')", "jig.vars.set: options must be a table" },
            .{ "jig.vars.set('a', 1, { persist = 'yes' })", "jig.vars.set: persist must be a boolean" },
            .{ "jig.vars.set('a', 1, { extra = true })", "jig.vars.set: unknown field extra" },
        };
        for (wrong) |case| {
            try t.load(case[0]);
            try testing.expectStringEndsWith(t.lastNotice(), case[1]);
        }
    }
}

test "jig.ui.surfaces sets, gets, lists, removes, and validates options in extension Lua" {
    const io = testing.io;
    var t: TestHost = undefined;
    try t.init(io, .{});
    defer t.deinit();

    var store: Surfaces = .init(testing.allocator, io);
    defer store.deinit();

    const Hooks = struct {
        fn set(ctx: *anyopaque, id: []const u8, spec: ?tools.Runtime.SurfaceSpec) anyerror!void {
            const s: *Surfaces = @ptrCast(@alignCast(ctx));
            if (spec) |given| {
                s.commitSet(.{
                    .id = id,
                    .agent = "",
                    .title = given.title,
                    .parts = given.parts,
                    .data = given.data,
                    .actions = given.actions,
                    .time = 1000,
                    .persist = given.persist,
                    .open = given.open,
                }) catch |err| switch (err) {
                    error.Retry => unreachable,
                    error.OutOfMemory => return error.OutOfMemory,
                };
            } else {
                _ = try s.remove(id, 1000);
            }
        }
        fn get(ctx: *anyopaque, arena: Allocator, id: []const u8) Allocator.Error!?tools.Runtime.Surface {
            const s: *Surfaces = @ptrCast(@alignCast(ctx));
            return s.getWithViews(arena, id);
        }
        fn list(ctx: *anyopaque, arena: Allocator) Allocator.Error![]const tools.Runtime.Surface {
            const s: *Surfaces = @ptrCast(@alignCast(ctx));
            return s.listWithViews(arena);
        }
    };
    t.host.core.ctx = &store;
    t.host.core.surfaces_set = Hooks.set;
    t.host.core.surfaces_get = Hooks.get;
    t.host.core.surfaces_list = Hooks.list;

    try t.loadClean(
        \\assert(jig.ui.surfaces.get("nvim") == nil)
        \\assert(#jig.ui.surfaces.list() == 0)
        \\jig.ui.surfaces.set("nvim", {
        \\  title = "Neovim",
        \\  body = { "row1\n", { "accent", { role = "accent", bold = true } } },
        \\  data = { cursor = { 1, 2 } },
        \\  actions = { "nvim.key" },
        \\})
        \\local s1 = jig.ui.surfaces.get("nvim")
        \\assert(s1.id == "nvim" and s1.agent == "" and s1.title == "Neovim" and s1.version == 1)
        \\assert(#s1.views == 0)
        \\assert(s1.data.cursor[2] == 2 and s1.actions[1] == "nvim.key")
        \\assert(s1.body[1].bundle["application/vnd.jig.segments+json"].text == "row1\naccent")
        \\jig.ui.surfaces.set("notes", { body = "plain" }, { persist = true, open = true })
        \\local all = jig.ui.surfaces.list()
        \\assert(#all == 2 and all[1].id == "nvim" and all[2].id == "notes")
        \\jig.ui.surfaces.set("nvim", nil)
        \\assert(jig.ui.surfaces.get("nvim") == nil)
        \\jig.ui.surfaces.set("tree", { body = {
        \\  { title = "src", fold = "expanded", parts = {
        \\    { id = "a", title = { "a.zig ", { "+1", { role = "added" } } }, fold = "collapsed",
        \\      bundle = { ["text/x-diff"] = "+a" }, parts = {
        \\        { bundle = { ["text/plain"] = "note" } },
        \\      } },
        \\    { id = "b", bundle = { ["text/plain"] = "b" } },
        \\  } },
        \\  { id = "a", title = "docs" },
        \\} })
        \\local tree = jig.ui.surfaces.get("tree").body
        \\assert(#tree == 2 and tree[1].title == "src" and tree[1].fold == "expanded")
        \\assert(tree[2].id == "a" and tree[2].title == "docs" and tree[2].parts == nil)
        \\local a = tree[1].parts[1]
        \\assert(#tree[1].parts == 2 and a.id == "a" and a.fold == "collapsed" and a.level == nil)
        \\assert(a.title[1] == "a.zig " and a.title[2][1] == "+1" and a.title[2][2].role == "added")
        \\assert(a.bundle["text/x-diff"] == "+a" and a.parts[1].bundle["text/plain"] == "note")
        \\assert(tree[1].parts[2].bundle["text/plain"] == "b")
        \\jig.ui.surfaces.set("copy", { body = tree })
        \\assert(jig.json.encode(jig.ui.surfaces.get("copy").body) == jig.json.encode(tree))
        \\jig.ui.surfaces.set("act", { body = {
        \\  {
        \\    title = "Card",
        \\    actions = {
        \\      { name = "card.open", label = "Open", icon = "eye", args = { n = 3 } },
        \\    },
        \\    bundle = { ["text/plain"] = "hi" },
        \\  },
        \\  {
        \\    actions = { { name = "card.refresh" } },
        \\  },
        \\} })
        \\local act = jig.ui.surfaces.get("act").body
        \\assert(#act == 2 and #act[1].actions == 1)
        \\assert(act[1].actions[1].name == "card.open" and act[1].actions[1].label == "Open")
        \\assert(act[1].actions[1].icon == "eye" and act[1].actions[1].args.n == 3)
        \\assert(act[2].actions[1].name == "card.refresh" and act[2].actions[1].label == nil)
        \\jig.ui.surfaces.set("inp", { body = {
        \\  {
        \\    id = "ask",
        \\    bundle = {
        \\      ["application/vnd.jig.input+json"] = {
        \\        action = "review.ask",
        \\        placeholder = "Ask about this...",
        \\        label = "Ask",
        \\        value = "",
        \\        field = "question",
        \\        args = { surface_id = "inp", rev = 2 },
        \\      },
        \\      ["text/plain"] = "Ask fallback",
        \\    },
        \\  },
        \\  {
        \\    bundle = {
        \\      ["application/vnd.jig.input+json"] = { action = "review.ping" },
        \\    },
        \\  },
        \\} })
        \\local inp = jig.ui.surfaces.get("inp").body
        \\assert(#inp == 2)
        \\local i1 = inp[1].bundle["application/vnd.jig.input+json"]
        \\assert(i1.action == "review.ask" and i1.placeholder == "Ask about this...")
        \\assert(i1.label == "Ask" and i1.value == "" and i1.field == "question")
        \\assert(i1.args.surface_id == "inp" and i1.args.rev == 2)
        \\assert(inp[1].bundle["text/plain"] == "Ask fallback")
        \\local i2 = inp[2].bundle["application/vnd.jig.input+json"]
        \\assert(i2.action == "review.ping" and i2.label == nil and i2.field == nil)
        \\jig.ui.surfaces.set("tabs", { body = {
        \\  {
        \\    layout = "tabs",
        \\    parts = {
        \\      {
        \\        id = "arch",
        \\        title = { "Arch ", { "v2", { role = "accent" } } },
        \\        bundle = { ["text/plain"] = "diagram" },
        \\        parts = {
        \\          { id = "notes", title = "Notes", fold = "collapsed", bundle = { ["text/plain"] = "inner" } },
        \\        },
        \\      },
        \\      { id = "code", title = "Code", layout = "stack", bundle = { ["text/plain"] = "fn main()" } },
        \\    },
        \\  },
        \\} })
        \\local tabs = jig.ui.surfaces.get("tabs").body
        \\assert(#tabs == 1 and tabs[1].layout == "tabs" and #tabs[1].parts == 2)
        \\assert(tabs[1].parts[1].id == "arch" and tabs[1].parts[1].layout == nil)
        \\assert(tabs[1].parts[1].parts[1].fold == "collapsed")
        \\assert(tabs[1].parts[2].id == "code" and tabs[1].parts[2].layout == nil)
        \\jig.ui.surfaces.set("reader", { body = { { title = "x", audience = { "ui" } } } })
        \\jig.ui.surfaces.set("reader", { body = jig.ui.surfaces.get("reader").body })
        \\assert(jig.ui.surfaces.get("reader").body[1].audience[1] == "ui")
        \\jig.ui.surfaces.set("reader", nil)
    );
    const input = "jig.ui.surfaces.set: body[1].bundle." ++ tools.content.mime_input;
    const wrong = [_]struct { []const u8, []const u8 }{
        .{ "jig.ui.surfaces.get(1)", "jig.ui.surfaces.get: id must be a string" },
        .{ "jig.ui.surfaces.set('', { body = 'x' })", "jig.ui.surfaces.set: id must be a non-empty string" },
        .{ "jig.ui.surfaces.set('   ', { body = 'x' })", "jig.ui.surfaces.set: id must be a non-empty string" },
        .{
            "jig.ui.surfaces.set('a\\nb', { body = 'x' })",
            "jig.ui.surfaces.set: id must not contain control characters",
        },
        .{ "jig.ui.surfaces.set('\\255', { body = 'x' })", "jig.ui.surfaces.set: id must be valid UTF-8" },
        .{ "jig.ui.surfaces.set('a', {})", "jig.ui.surfaces.set: body is required" },
        .{
            "jig.ui.surfaces.set('a', { body = { { fold = 'collapsed', bundle = {} } } })",
            "jig.ui.surfaces.set: body[1]: a part with fold needs a title",
        },
        .{ "jig.ui.surfaces.set('a', { body = 'x', name = 'y' })", "jig.ui.surfaces.set: unknown field name" },
        .{
            "jig.ui.surfaces.set('a', { body = { { title = 'x', folded = true } } })",
            "jig.ui.surfaces.set: body[1]: unknown field folded",
        },
        .{
            "jig.ui.surfaces.set('a', { body = { { title = 'x', fold = 'shut' } } })",
            "jig.ui.surfaces.set: body[1].fold must be one of collapsed, expanded",
        },
        .{
            "jig.ui.surfaces.set('a', { body = { { title = 'x', layout = 'grid' } } })",
            "jig.ui.surfaces.set: body[1].layout must be one of stack, tabs",
        },
        .{
            "jig.ui.surfaces.set('a', { body = { { layout = 'tabs' } } })",
            "jig.ui.surfaces.set: body[1]: a part with layout \"tabs\" needs at least one child part",
        },
        .{
            "jig.ui.surfaces.set('a', { body = { { layout = 'tabs', parts = {} } } })",
            "jig.ui.surfaces.set: body[1]: a part with layout \"tabs\" needs at least one child part",
        },
        .{
            "jig.ui.surfaces.set('a', { body = { { layout = 'tabs'," ++
                " parts = { { bundle = { ['text/plain'] = 'x' } } } } } })",
            "jig.ui.surfaces.set: body[1]: each child of a tabs part needs a title",
        },
        .{
            "jig.ui.surfaces.set('a', { body = { { layout = 'tabs'," ++
                " parts = { { title = 'A', fold = 'collapsed', bundle = { ['text/plain'] = 'x' } } } } } })",
            "jig.ui.surfaces.set: body[1]: a direct child of a tabs part cannot have fold",
        },
        .{
            "jig.ui.surfaces.set('a', { body = { { title = 'x', parts = { { id = 'p', title = 'y' }," ++
                " { id = 'p', title = 'z' } } } } })",
            "jig.ui.surfaces.set: body[1].parts[2].id is p, as in an earlier part",
        },
        .{
            "jig.ui.surfaces.set('a', { body = { { title = 'x', id = 1 } } })",
            "jig.ui.surfaces.set: body[1].id must be a non-empty string",
        },
        .{
            "jig.ui.surfaces.set('a', { body = { { parts = { { title = 'y' } } } } })",
            "jig.ui.surfaces.set: body[1]: a part needs a title, a bundle, actions, or layout = \"tabs\"",
        },
        .{
            "local p = { title = 'x' } p.parts = { p } jig.ui.surfaces.set('a', { body = { p } })",
            "parts[1].parts is nested more than 16 levels deep",
        },
        .{
            "jig.ui.surfaces.set('a', { title = 'hi\\0', body = 'x' })",
            "jig.ui.surfaces.set: title must be text without NUL bytes",
        },
        .{
            "jig.ui.surfaces.set('a', { body = 'hi\\0' })",
            "jig.ui.surfaces.set: body must be text without NUL bytes",
        },
        .{
            "jig.ui.surfaces.set('a', { body = '\\255' })",
            "jig.ui.surfaces.set: body must be valid UTF-8",
        },
        .{
            "jig.ui.surfaces.set('a', { body = string.rep('x', 5 * 1024 * 1024 + 1) })",
            "jig.ui.surfaces.set: body exceeds the 5 MB limit",
        },
        .{
            "jig.ui.surfaces.set('a', { body = 'x', data = string.rep('y', 5 * 1024 * 1024 + 1) })",
            "jig.ui.surfaces.set: data exceeds the 5 MB limit",
        },
        .{ "jig.ui.surfaces.set('a', { body = 'x' }, { extra = true })", "jig.ui.surfaces.set: unknown field extra" },
        .{
            "jig.ui.surfaces.set('a', { body = 'x' }, { open = 'yes' })",
            "jig.ui.surfaces.set: open must be a boolean",
        },
        .{
            "jig.ui.surfaces.set('a', { body = 'x' }, { persist = 1 })",
            "jig.ui.surfaces.set: persist must be a boolean",
        },
        .{
            "jig.ui.surfaces.set('a', { body = { { title = 'x', actions = 'bad' } } })",
            "jig.ui.surfaces.set: body[1].actions must be a list",
        },
        .{
            "jig.ui.surfaces.set('a', { body = { { title = 'x', actions = { name = 'foo' } } } })",
            "jig.ui.surfaces.set: body[1].actions must be a list without names or gaps",
        },
        .{
            "jig.ui.surfaces.set('a', { body = { { title = 'x', actions = { 'bad' } } } })",
            "jig.ui.surfaces.set: body[1].actions[1] must be a table",
        },
        .{
            "jig.ui.surfaces.set('a', { body = { { title = 'x', actions = { {} } } } })",
            "jig.ui.surfaces.set: body[1].actions[1].name is required",
        },
        .{
            "jig.ui.surfaces.set('a', { body = { { title = 'x', actions = { " ++
                "{ name = string.rep('a', 129) } } } } })",
            "jig.ui.surfaces.set: body[1].actions[1].name exceeds 128 bytes",
        },
        .{
            "jig.ui.surfaces.set('a', { body = { { title = 'x', actions = { " ++
                "{ name = 'ok', label = string.rep('b', 129) } } } } })",
            "jig.ui.surfaces.set: body[1].actions[1].label exceeds 128 bytes",
        },
        .{
            "jig.ui.surfaces.set('a', { body = { { title = 'x', actions = { " ++
                "{ name = 'ok', icon = string.rep('c', 65) } } } } })",
            "jig.ui.surfaces.set: body[1].actions[1].icon exceeds 64 bytes",
        },
        .{
            "jig.ui.surfaces.set('a', { body = { { title = 'x', actions = { " ++
                "{ name = 'ok', args = { big = string.rep('z', 65 * 1024) } } } } } })",
            "jig.ui.surfaces.set: body[1].actions[1].args exceeds 64 KB",
        },
        .{
            "jig.ui.surfaces.set('a', { body = { { title = 'x', actions = { { name = 'a\\nb' } } } } })",
            "jig.ui.surfaces.set: body[1].actions[1].name must not contain control characters",
        },
        .{
            "jig.ui.surfaces.set('a', { body = { { title = 'x', actions = { { name = 'ok', extra = 1 } } } } })",
            "jig.ui.surfaces.set: body[1].actions[1]: unknown field extra",
        },
        .{
            "jig.ui.surfaces.set('a', { body = { { title = 'x', actions = { { name = 'ok', args = 'str' } } } } })",
            "jig.ui.surfaces.set: body[1].actions[1].args must be a table",
        },
        .{
            "jig.ui.surfaces.set('a', { body = { { title = 'x', actions = { " ++
                "{ name = 'ok', args = { fn = function() end } } } } } })",
            "jig.ui.surfaces.set: body[1].actions[1].args:",
        },
        .{
            "local a = {} for i = 1, 17 do a[i] = { name = 'act' .. i } end " ++
                "jig.ui.surfaces.set('a', { body = { { title = 'x', actions = a } } })",
            "jig.ui.surfaces.set: body[1]: a part may have at most 16 actions",
        },
        .{
            "jig.ui.surfaces.set('a', { body = { { bundle = { " ++
                "['application/vnd.jig.input+json'] = 'bad' } } } })",
            input ++ " must be a table",
        },
        .{
            "jig.ui.surfaces.set('a', { body = { { bundle = { " ++
                "['application/vnd.jig.input+json'] = {} } } } })",
            input ++ ".action is required",
        },
        .{
            "jig.ui.surfaces.set('a', { body = { { bundle = { " ++
                "['application/vnd.jig.input+json'] = { action = '  ' } } } } })",
            input ++ ".action must be a non-empty string",
        },
        .{
            "jig.ui.surfaces.set('a', { body = { { bundle = { " ++
                "['application/vnd.jig.input+json'] = { action = string.rep('a', 129) } } } } })",
            input ++ ".action exceeds 128 bytes",
        },
        .{
            "jig.ui.surfaces.set('a', { body = { { bundle = { " ++
                "['application/vnd.jig.input+json'] = { action = 'a\\nb' } } } } })",
            input ++ ".action must not contain control characters",
        },
        .{
            "jig.ui.surfaces.set('a', { body = { { bundle = { " ++
                "['application/vnd.jig.input+json'] = { action = 'ok', extra = 1 } } } } })",
            input ++ ": unknown field extra",
        },
        .{
            "jig.ui.surfaces.set('a', { body = { { bundle = { " ++
                "['application/vnd.jig.input+json'] = { action = 'ok', placeholder = string.rep('p', 257) } } } } })",
            input ++ ".placeholder exceeds 256 bytes",
        },
        .{
            "jig.ui.surfaces.set('a', { body = { { bundle = { " ++
                "['application/vnd.jig.input+json'] = { action = 'ok', placeholder = 'a\\tb' } } } } })",
            input ++ ".placeholder must not contain control characters",
        },
        .{
            "jig.ui.surfaces.set('a', { body = { { bundle = { " ++
                "['application/vnd.jig.input+json'] = { action = 'ok', label = string.rep('l', 65) } } } } })",
            input ++ ".label exceeds 64 bytes",
        },
        .{
            "jig.ui.surfaces.set('a', { body = { { bundle = { " ++
                "['application/vnd.jig.input+json'] = { action = 'ok', icon = string.rep('i', 65) } } } } })",
            input ++ ".icon exceeds 64 bytes",
        },
        .{
            "jig.ui.surfaces.set('a', { body = { { bundle = { " ++
                "['application/vnd.jig.input+json'] = { action = 'ok', icon = 'a\\nb' } } } } })",
            input ++ ".icon must not contain control characters",
        },
        .{
            "jig.ui.surfaces.set('a', { body = { { bundle = { " ++
                "['application/vnd.jig.input+json'] = { action = 'ok', value = string.rep('v', 4097) } } } } })",
            input ++ ".value exceeds 4096 bytes",
        },
        .{
            "jig.ui.surfaces.set('a', { body = { { bundle = { " ++
                "['application/vnd.jig.input+json'] = { action = 'ok', value = '\\255' } } } } })",
            input ++ ".value must be valid UTF-8",
        },
        .{
            "jig.ui.surfaces.set('a', { body = { { bundle = { " ++
                "['application/vnd.jig.input+json'] = { action = 'ok', field = '' } } } } })",
            input ++ ".field must be a non-empty string",
        },
        .{
            "jig.ui.surfaces.set('a', { body = { { bundle = { " ++
                "['application/vnd.jig.input+json'] = { action = 'ok', field = '   ' } } } } })",
            input ++ ".field must be a non-empty string",
        },
        .{
            "jig.ui.surfaces.set('a', { body = { { bundle = { " ++
                "['application/vnd.jig.input+json'] = { action = 'ok', value = 'a\\0b' } } } } })",
            input ++ ".value must not contain control characters",
        },
        .{
            "jig.ui.surfaces.set('a', { body = { { bundle = { " ++
                "['application/vnd.jig.input+json'] = { action = 'ok', field = string.rep('f', 65) } } } } })",
            input ++ ".field exceeds 64 bytes",
        },
        .{
            "jig.ui.surfaces.set('a', { body = { { bundle = { " ++
                "['application/vnd.jig.input+json'] = { action = 'ok', args = 'bad' } } } } })",
            input ++ ".args must be a table",
        },
        .{
            "jig.ui.surfaces.set('a', { body = { { bundle = { " ++
                "['application/vnd.jig.input+json'] = { action = 'ok', args = { 1, 2 } } } } } })",
            input ++ ": args must be a JSON object",
        },
        .{
            "jig.ui.surfaces.set('a', { body = { { bundle = { " ++
                "['application/vnd.jig.input+json'] = { action = 'ok', " ++
                "args = { big = string.rep('z', 65 * 1024) } } } } } })",
            input ++ ".args exceeds 64 KB",
        },
        .{
            "jig.ui.surfaces.set('a', { body = { { bundle = { " ++
                "['application/vnd.jig.input+json'] = { action = 'ok', args = { fn = function() end } } } } } })",
            input ++ ".args:",
        },
    };
    var mismatches: usize = 0;
    for (wrong) |case| {
        try t.load(case[0]);
        if (std.mem.find(u8, t.lastNotice(), case[1]) == null) {
            std.debug.print("want: {s}\ngot: {s}\n", .{ case[1], t.lastNotice() });
            mismatches += 1;
        }
    }
    try testing.expectEqual(0, mismatches);
    var drained = store.drainPending();
    defer {
        for (drained.items) |ch| ch.deinit(testing.allocator);
        drained.deinit(testing.allocator);
    }
    try testing.expect(!drained.items[0].update.surface.open);
    try testing.expect(drained.items[1].update.surface.open);
}

test "a surface_view hook gets surface id and active UI views" {
    var t: TestHost = undefined;
    try t.init(testing.io, .{});
    defer t.deinit();

    try t.loadClean(
        \\seen = {}
        \\jig.on("surface_view", function(_, event)
        \\  seen[#seen + 1] = event
        \\end)
        \\jig.on("surface_view", function() error("broken", 0) end)
    );
    t.made = t.builder.registry();
    try testing.expect(t.made.hasSurfaceView());

    const views = [_]tools.Runtime.SurfaceViewer{
        .{ .ui = "tui", .cols = 118, .rows = 68 },
        .{ .ui = "web", .width = 720, .height = 640 },
    };
    var seen_notices: usize = 0;
    const Counter = struct {
        fn send(ctx: *anyopaque, _: tools.Notify.Level, _: []const u8) void {
            const n: *usize = @ptrCast(@alignCast(ctx));
            n.* += 1;
        }
    };
    t.made.surfaceView(
        .{ .agent_id = "s", .cwd = "/work" },
        .{ .id = "nvim", .views = &views },
        null,
        .{ .ctx = &seen_notices, .send = Counter.send },
    );
    try testing.expectEqual(@as(usize, 1), seen_notices);

    try t.host.vm.run(
        \\assert(#seen == 1)
        \\assert(seen[1].id == "nvim")
        \\assert(#seen[1].views == 2)
        \\assert(seen[1].views[1].ui == "tui" and seen[1].views[1].cols == 118 and seen[1].views[1].rows == 68)
        \\assert(seen[1].views[1].width == nil and seen[1].views[1].height == nil)
        \\assert(seen[1].views[2].ui == "web" and seen[1].views[2].width == 720 and seen[1].views[2].height == 640)
        \\assert(seen[1].views[2].cols == nil and seen[1].views[2].rows == nil)
    , "=test");
}

test "an action that fails gives a notice" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        try t.loadClean(
            "jig.action { name = 'demo.unlucky', label = 'Unlucky', execute = function() error('no luck') end }",
        );
        const caller = t.host.caller();
        try callAction(&t, caller.lookup.?(caller.ctx, "demo.unlucky").?, "");
        try testing.expect(std.mem.find(u8, t.lastNotice(), "no luck") != null);
    }
}

test "jig.action returns JSON-encoded value and reports Lua errors to caller" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        try t.loadClean(
            \\jig.action {
            \\  name = "demo.double",
            \\  label = "Double",
            \\  execute = function(_, args)
            \\    return { doubled = (args and args.n or 0) * 2 }
            \\  end,
            \\}
            \\jig.action {
            \\  name = "demo.empty",
            \\  label = "Empty",
            \\  execute = function() end,
            \\}
            \\jig.action {
            \\  name = "demo.boom",
            \\  label = "Boom",
            \\  execute = function() error("bad input") end,
            \\}
            \\jig.action {
            \\  name = "demo.odd",
            \\  label = "Odd",
            \\  execute = function() return print end,
            \\}
        );

        const Capture = struct {
            const Self = @This();
            io: Io,
            gpa: Allocator,
            done: Io.Event = .unset,
            is_err: bool = false,
            text: []u8 = &.{},

            fn callback(self: *Self) actions.Caller.Done {
                return .{ .ctx = self, .run = onDone };
            }

            fn onDone(ctx: *anyopaque, outcome: actions.Caller.Outcome) void {
                const self: *Self = @ptrCast(@alignCast(ctx));
                switch (outcome) {
                    .ok => |json| {
                        self.is_err = false;
                        self.text = if (json.len > 0) self.gpa.dupe(u8, json) catch &.{} else &.{};
                    },
                    .err => |msg| {
                        self.is_err = true;
                        self.text = if (msg.len > 0) self.gpa.dupe(u8, msg) catch &.{} else &.{};
                    },
                }
                self.done.set(self.io);
            }

            fn deinit(self: *Self) void {
                if (self.text.len > 0) self.gpa.free(self.text);
                self.* = undefined;
            }
        };

        const caller = t.host.caller();
        {
            var cap: Capture = .{ .io = io, .gpa = testing.allocator };
            defer cap.deinit();
            const fn_ref = caller.lookup.?(caller.ctx, "demo.double").?;
            try caller.call(caller.ctx, fn_ref, "{\"n\":21}", null, "", cap.callback());
            try cap.done.wait(io);
            try testing.expect(!cap.is_err);
            try testing.expectEqualStrings("{\"doubled\":42}", cap.text);
        }
        {
            var cap: Capture = .{ .io = io, .gpa = testing.allocator };
            defer cap.deinit();
            try caller.call(caller.ctx, caller.lookup.?(caller.ctx, "demo.empty").?, "", null, "", cap.callback());
            try cap.done.wait(io);
            try testing.expect(!cap.is_err);
            try testing.expectEqualStrings("", cap.text);
        }
        {
            var cap: Capture = .{ .io = io, .gpa = testing.allocator };
            defer cap.deinit();
            try caller.call(caller.ctx, caller.lookup.?(caller.ctx, "demo.boom").?, "", null, "", cap.callback());
            try cap.done.wait(io);
            try testing.expect(cap.is_err);
            try testing.expect(std.mem.find(u8, cap.text, "bad input") != null);
        }
        {
            var cap: Capture = .{ .io = io, .gpa = testing.allocator };
            defer cap.deinit();
            try caller.call(caller.ctx, caller.lookup.?(caller.ctx, "demo.odd").?, "", null, "", cap.callback());
            try cap.done.wait(io);
            try testing.expect(cap.is_err);
            try testing.expect(std.mem.find(u8, cap.text, "has no JSON form") != null);
        }
        {
            var cap: Capture = .{ .io = io, .gpa = testing.allocator };
            defer cap.deinit();
            try caller.call(caller.ctx, caller.lookup.?(caller.ctx, "demo.double").?, "", null, "", cap.callback());
            try cap.done.wait(io);
            try testing.expectEqualStrings("{\"doubled\":0}", cap.text);
        }
    }
}

/// Runs the function `function` of a key and waits until it ended.
fn callAction(t: *TestHost, function: i32, args_json: []const u8) !void {
    return callActionFrom(t, function, args_json, null);
}

fn callActionFrom(t: *TestHost, function: i32, args_json: []const u8, peer: ?u32) !void {
    var ended: EndedEvent = .{ .io = t.dir.tmp.io };
    const caller = t.host.caller();
    try caller.call(caller.ctx, function, args_json, peer, "", ended.doneCallback());
    try ended.event.wait(ended.io);
}

/// An event that is set once the work ended.
const EndedEvent = struct {
    io: Io,
    event: Io.Event = .unset,

    fn callback(self: *EndedEvent) Ended {
        return .{ .ctx = self, .run = run };
    }

    fn doneCallback(self: *EndedEvent) actions.Caller.Done {
        return .{ .ctx = self, .run = runDone };
    }

    fn run(ctx: *anyopaque) void {
        const self: *EndedEvent = @ptrCast(@alignCast(ctx));
        self.event.set(self.io);
    }

    fn runDone(ctx: *anyopaque, _: actions.Caller.Outcome) void {
        const self: *EndedEvent = @ptrCast(@alignCast(ctx));
        self.event.set(self.io);
    }
};

test "the function of an action runs until it is stopped" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        t.host.cwd = t.dir.root;
        try t.loadClean(
            \\jig.action { name = 'demo.spin', label = 'Spin', execute = function()
            \\  assert(jig.fs.write('started', '')); while true do end
            \\end }
        );
        var ended: EndedEvent = .{ .io = io };
        const caller = t.host.caller();
        try caller.call(caller.ctx, caller.lookup.?(caller.ctx, "demo.spin").?, "", null, "", ended.doneCallback());
        try waitForFile(&t, "started");
        caller.stop(caller.ctx);
        try ended.event.wait(io);
        try testing.expect(std.mem.find(u8, t.lastNotice(), "interrupted") != null);
    }
}

test "the function of an action gets the context of the agent that runs it" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        const Agents = struct {
            const Self = @This();
            def: agents.Definition = .{ .name = "default", .description = "" },

            fn metadata(ctx: *anyopaque, arena: Allocator, id: []const u8) Allocator.Error!?tools.Context.Metadata {
                const self: *Self = @ptrCast(@alignCast(ctx));
                if (!std.mem.eql(u8, id, "s/2")) return null;
                return .{
                    .session = "s",
                    .cwd = try arena.dupe(u8, "/work/child"),
                    .agent = &self.def,
                    .agent_id = try arena.dupe(u8, "s/2"),
                    .parent = "s",
                    .model = "fake/child",
                };
            }
        };
        var fake: Agents = .{};
        t.host.core = .{ .ctx = &fake, .agent_metadata = Agents.metadata };
        try t.loadClean(
            \\jig.action { name = 'demo.who', label = 'Who', execute = function(ctx)
            \\  seen = { id = ctx.agent and ctx.agent.id, cwd = ctx.cwd, model = ctx.model }
            \\end }
        );
        var ended: EndedEvent = .{ .io = io };
        const caller = t.host.caller();
        try caller.call(caller.ctx, caller.lookup.?(caller.ctx, "demo.who").?, "", null, "s/2", ended.doneCallback());
        try ended.event.wait(io);
        try t.host.vm.run(
            \\assert(seen.id == "s/2", tostring(seen.id))
            \\assert(seen.cwd == "/work/child", seen.cwd)
            \\assert(seen.model == "fake/child", tostring(seen.model))
        , "=test");
    }
}

test "the host stops the functions of actions that run when it ends" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        try t.loadClean(
            "jig.action { name = 'demo.spin', label = 'Spin', execute = function() while true do end end }",
        );
        var ended: EndedEvent = .{ .io = io };
        const caller = t.host.caller();
        try caller.call(caller.ctx, caller.lookup.?(caller.ctx, "demo.spin").?, "", null, "", ended.doneCallback());
        t.deinit();
        try testing.expect(ended.event.isSet());
    }
}

test "an action waits for a command while other Lua code runs" {
    var t: TestHost = undefined;
    try t.init(testing.io, .{});
    defer t.deinit();
    var gate: CommandGate = undefined;
    try gate.init(&t);
    defer gate.deinit();
    try t.loadClean(
        \\jig.action { name = 'demo.wait', label = 'Wait', execute = function() code = jig.exec(gate).code end }
    );
    const caller = t.host.caller();
    var calling = try testing.io.concurrent(callAction, .{ &t, caller.lookup.?(caller.ctx, "demo.wait").?, "" });
    try gate.open(&t);
    try calling.await(testing.io);
    try t.loadClean("assert(code == 0)");
}

test "ctx.actions lists the actions of the agent of ctx and runs them for it" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        var fake: FakeActor = .{ .hints = &.{
            .{ .name = "interrupt", .label = "interrupt" },
            .{ .name = "mine.go", .label = "go" },
        } };
        defer fake.triggered.deinit(testing.allocator);
        defer fake.listed.deinit(testing.allocator);
        t.host.core = fake.coreHooks();
        try t.loadClean(
            \\jig.tool { name = "act", advance = function(ctx)
            \\  local a = ctx.actions
            \\  assert(a == ctx.actions)
            \\  assert(a.mine.go.label == "go" and a.mine.go.name == "mine.go")
            \\  assert(a.mine.go.key == nil and a.interrupt.key == nil)
            \\  assert(a.mine.stop == nil)
            \\  assert(a.interrupt.trigger() == true)
            \\  stale = a.mine.go
            \\  return "ok"
            \\end }
            \\jig.on("ui_attach", function(ctx) outside = ctx.actions end)
        );
        t.dir.metadata.agent_id = "s/2";
        try testing.expectEqualStrings("ok", t.call("act", "{}").text);
        try testing.expectEqualStrings("s/2;", fake.listed.items);
        try testing.expectEqualStrings("s/2 interrupt;", fake.triggered.items);

        fake.hints = fake.hints[0..1];
        try t.loadClean("assert(stale.trigger() == false)");

        _ = try t.uiOptions();
        try t.loadClean("assert(outside == nil)");
        try t.loadClean("assert(jig.actions == nil)");
    }
}

test "ctx.calls lists the running calls of the agent of ctx and runs their actions" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        var fake: FakeActor = .{ .calls = &.{.{ .id = "c1", .name = "bash", .actions = &.{
            .{ .name = "tool_stop", .label = "Stop" },
            .{ .name = "tool_background", .label = "Run in background" },
        } }} };
        defer fake.triggered.deinit(testing.allocator);
        defer fake.listed.deinit(testing.allocator);
        t.host.core = fake.coreHooks();
        try t.loadClean(
            \\jig.tool { name = "act", advance = function(ctx)
            \\  local calls = ctx.calls
            \\  assert(calls == ctx.calls and #calls == 1)
            \\  local call = calls[1]
            \\  assert(call.id == "c1" and call.name == "bash")
            \\  assert(call.actions.tool_background.label == "Run in background")
            \\  assert(call.actions.tool_background.trigger() == true)
            \\  stale = call.actions.tool_stop
            \\  return "ok"
            \\end }
            \\jig.on("ui_attach", function(ctx) outside = ctx.calls end)
        );
        t.dir.metadata.agent_id = "s/2";
        try testing.expectEqualStrings("ok", t.call("act", "{}").text);
        try testing.expectEqualStrings("s/2;", fake.listed.items);
        try testing.expectEqualStrings("s/2 c1 tool_background;", fake.triggered.items);

        fake.calls = &.{};
        try t.loadClean("assert(stale.trigger() == false)");

        _ = try t.uiOptions();
        try t.loadClean("assert(outside == nil)");
    }
}

test "jig.action registers, replaces, validates and exposes custom actions" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();

        try t.loadClean(
            \\calls = {}
            \\jig.action {
            \\  name = "git.status",
            \\  label = "Git status",
            \\  description = "Show working tree changes",
            \\  execute = function(_, args) calls[#calls + 1] = args and args.mode or "default" end,
            \\}
        );

        const caller = t.host.caller();
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const list = try caller.list.?(caller.ctx, arena_state.allocator());
        try testing.expectEqual(@as(usize, 1), list.len);
        try testing.expectEqualStrings("git.status", list[0].available.name);
        try testing.expectEqualStrings("Git status", list[0].available.label);
        try testing.expectEqualStrings("Show working tree changes", list[0].available.description);
        try testing.expectEqual(@as(usize, 0), list[0].ui.len);

        const ref = caller.lookup.?(caller.ctx, "git.status").?;
        try callAction(&t, ref, "{\"mode\":\"short\"}");
        try t.loadClean("assert(#calls == 1 and calls[1] == 'short')");

        try t.loadClean(
            \\jig.action {
            \\  name = "git.status",
            \\  label = "Status",
            \\  ui = "tui",
            \\  execute = function() calls[#calls + 1] = "v2" end,
            \\}
            \\jig.action {
            \\  name = "multi.ui",
            \\  label = "Multi",
            \\  ui = { "tui", "web" },
            \\  execute = function() end,
            \\}
        );
        const updated = try caller.list.?(caller.ctx, arena_state.allocator());
        try testing.expectEqual(@as(usize, 2), updated.len);
        try testing.expectEqualStrings("Status", updated[0].available.label);
        try testing.expectEqualStrings("", updated[0].available.description);
        try testing.expectEqual(@as(usize, 1), updated[0].ui.len);
        try testing.expectEqualStrings("tui", updated[0].ui[0]);
        try testing.expectEqual(@as(usize, 2), updated[1].ui.len);
        try testing.expectEqualStrings("tui", updated[1].ui[0]);
        try testing.expectEqualStrings("web", updated[1].ui[1]);
        try callAction(&t, caller.lookup.?(caller.ctx, "git.status").?, "");
        try t.loadClean("assert(#calls == 2 and calls[2] == 'v2')");

        const bad_names = [_]struct { name: []const u8, message: []const u8 }{
            .{ .name = "foo", .message = "name must be namespace.name" },
            .{ .name = "compact", .message = "name must be namespace.name" },
            .{ .name = "a.b.c", .message = "invalid name 'b.c'" },
            .{ .name = "a..b", .message = "invalid name '.b'" },
            .{ .name = ".a", .message = "invalid namespace ''" },
            .{ .name = "demo.", .message = "invalid name ''" },
            .{ .name = "Demo.run", .message = "invalid namespace 'Demo'" },
            .{ .name = "jig.foo", .message = "namespace 'jig' is reserved" },
        };
        for (bad_names) |bad| {
            const before = t.host.notices.items.len;
            try t.load(try arena_state.allocator().print(
                "jig.action {{ name = '{s}', label = 'x', execute = function() end }}",
                .{bad.name},
            ));
            try testing.expect(t.host.notices.items.len > before);
            const notice = t.host.notices.items[before];
            try testing.expect(std.mem.find(u8, notice.text, bad.message) != null);
        }

        const invalid = [_][]const u8{
            "jig.action { name = '', label = 'x', execute = function() end }",
            "jig.action { name = 'demo.ok', label = '', execute = function() end }",
            "jig.action { name = 'demo.ok', label = 'Ok', execute = 1 }",
            "jig.action { name = 'demo.ok', label = 'Ok', ui = '', execute = function() end }",
            "jig.action { name = 'demo.ok', label = 'Ok', ui = {}, execute = function() end }",
            "jig.action { name = 'demo.ok', label = 'Ok', ui = { '' }, execute = function() end }",
            "jig.action { name = 'demo.ok', label = 'Ok', ui = { 1 }, execute = function() end }",
            "jig.action { name = 'demo.ok', label = 'Ok', ui = 42, execute = function() end }",
        };
        for (invalid) |code| {
            const before = t.host.notices.items.len;
            try t.load(code);
            try testing.expect(t.host.notices.items.len > before);
        }
    }
}

test "jig.action supports hidden flag and declarative params with static and dynamic options" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();

        try t.loadClean(
            \\jig.action {
            \\  name = "internal.cb",
            \\  hidden = true,
            \\  execute = function(_, args) return args end,
            \\}
            \\jig.action {
            \\  name = "visible.act",
            \\  label = "Visible action",
            \\  hidden = false,
            \\  execute = function() end,
            \\}
            \\jig.action {
            \\  name = "thread.open",
            \\  label = "Open thread",
            \\  params = {
            \\    {
            \\      name = "space",
            \\      label = "Space",
            \\      options = {
            \\        "alpha",
            \\        { label = "Beta", detail = "Second space", value = { id = 2 } },
            \\      },
            \\      selected = 2,
            \\      skipsingle = true,
            \\    },
            \\    {
            \\      name = "thread",
            \\      label = "Thread",
            \\      custom = true,
            \\      placeholder = "Pick or paste ID",
            \\      options = function(_, args)
            \\        local sp = args and args.space or "none"
            \\        return {
            \\          options = {
            \\            { label = "Latest in " .. tostring(sp), value = "t-1" },
            \\          },
            \\          selected = 1,
            \\          placeholder = "Thread for " .. tostring(sp),
            \\        }
            \\      end,
            \\    },
            \\    {
            \\      name = "note",
            \\      required = false,
            \\      prompt = true,
            \\      value = "hi",
            \\      placeholder = "Optional note",
            \\    },
            \\  },
            \\  execute = function(_, args) return args end,
            \\}
        );

        const caller = t.host.caller();
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const list = try caller.list.?(caller.ctx, arena_state.allocator());
        try testing.expectEqual(@as(usize, 3), list.len);

        try testing.expect(list[0].available.hidden);
        try testing.expectEqualStrings("", list[0].available.label);

        try testing.expect(!list[1].available.hidden);
        try testing.expectEqualStrings("Visible action", list[1].available.label);

        try testing.expect(!list[2].available.hidden);
        const params = list[2].available.params;
        try testing.expectEqual(@as(usize, 3), params.len);

        try testing.expectEqualStrings("space", params[0].name);
        try testing.expectEqual(actions.Param.Kind.choice, params[0].kind);
        try testing.expect(params[0].required);
        try testing.expect(params[0].prompt);
        try testing.expect(params[0].skip_single);
        try testing.expect(!params[0].dynamic);
        try testing.expectEqual(@as(usize, 2), params[0].options.len);
        try testing.expectEqualStrings("alpha", params[0].options[0].label);
        try testing.expectEqualStrings("", params[0].options[0].value.text);
        try testing.expectEqualStrings("Beta", params[0].options[1].label);
        try testing.expectEqualStrings("Second space", params[0].options[1].detail);
        try testing.expectEqualStrings("{\"id\":2}", params[0].options[1].value.text);
        try testing.expectEqualSlices(u32, &.{1}, params[0].selected);

        try testing.expectEqualStrings("thread", params[1].name);
        try testing.expectEqual(actions.Param.Kind.choice, params[1].kind);
        try testing.expect(params[1].dynamic);
        try testing.expect(params[1].custom);
        try testing.expectEqual(@as(usize, 0), params[1].options.len);

        try testing.expectEqualStrings("note", params[2].name);
        try testing.expectEqual(actions.Param.Kind.text, params[2].kind);
        try testing.expect(!params[2].required);
        try testing.expect(params[2].prompt);
        try testing.expectEqualStrings("hi", params[2].value);
        try testing.expectEqualStrings("Optional note", params[2].placeholder);

        const opt_ref = caller.lookup_param.?(caller.ctx, "thread.open", "thread").?;
        const Wait = struct {
            const Self = @This();
            io: Io,
            event: Io.Event = .unset,
            outcome: ?actions.Caller.Outcome = null,
            fn run(ctx: *anyopaque, outcome: actions.Caller.Outcome) void {
                const self: *Self = @ptrCast(@alignCast(ctx));
                self.outcome = switch (outcome) {
                    .ok => |text| .{ .ok = testing.allocator.dupe(u8, text) catch unreachable },
                    .err => |text| .{ .err = testing.allocator.dupe(u8, text) catch unreachable },
                };
                self.event.set(self.io);
            }
        };
        var wait: Wait = .{ .io = io };
        try caller.call_options.?(
            caller.ctx,
            opt_ref,
            "{\"space\":\"alpha\"}",
            null,
            "",
            .{ .ctx = &wait, .run = Wait.run },
        );
        try wait.event.wait(io);
        defer switch (wait.outcome.?) {
            .ok => |s| testing.allocator.free(s),
            .err => |s| testing.allocator.free(s),
        };
        const parsed = try std.json.parseFromSlice(
            actions.OptionsResult,
            testing.allocator,
            wait.outcome.?.ok,
            .{},
        );
        defer parsed.deinit();
        try testing.expectEqual(@as(usize, 1), parsed.value.options.len);
        try testing.expectEqualStrings("Latest in alpha", parsed.value.options[0].label);
        try testing.expectEqualStrings("\"t-1\"", parsed.value.options[0].value.text);
        try testing.expectEqualSlices(u32, &.{0}, parsed.value.selected);
        try testing.expectEqualStrings("Thread for alpha", parsed.value.placeholder);

        const invalid = [_][]const u8{
            "jig.action { name = 'demo.b1', label = 'x', hidden = 'yes', execute = function() end }",
            "jig.action { name = 'demo.b2', hidden = false, execute = function() end }",
            "jig.action { name = 'demo.b3', execute = function() end }",
            "jig.action { name = 'demo.b4', label = 'x', params = 'no', execute = function() end }",
            "jig.action { name = 'demo.b5', label = 'x', params = { { name = '' } }, execute = function() end }",
            "jig.action { name = 'demo.b6', label = 'x', params = {{name='a'},{name='a'}}, execute = function() end }",
            "jig.action{name='demo.b7',label='x',params={{name='a',options=123}},execute=function() end}",
            "jig.action{name='demo.b8',label='x',params={{name='a',options={'x'},selected=0}},execute=function() end}",
            "jig.action{name='demo.b9',label='x',params={{name='a',options={'x'},selected=2}},execute=function() end}",
        };
        for (invalid) |code| {
            const before = t.host.notices.items.len;
            try t.load(code);
            try testing.expect(t.host.notices.items.len > before);
        }
    }
}

/// Records the UI actions that a host runs and delivers their results.
const FakeUiCore = struct {
    const Data = struct {
        targets: u32 = 1,
        next: u32 = 1,
        handler: ?Core.UiResultHandler = null,
        calls: std.ArrayList(u8) = .empty,
        cancelled: std.ArrayList(u32) = .empty,
    };

    io: Io,
    state: Locked(Data) = .init(.{}),

    fn coreHooks(self: *FakeUiCore) Host.CoreHooks {
        return .{ .ctx = self, .run_ui_action = run, .cancel_ui_action = cancel, .list_uis = list };
    }

    fn run(
        ctx: *anyopaque,
        peer: ?u32,
        ui: []const u8,
        name: []const u8,
        args: []const u8,
        handler: ?Core.UiResultHandler,
    ) ?Core.UiCall {
        const self: *FakeUiCore = @ptrCast(@alignCast(ctx));
        const guard = self.state.lock(self.io);
        defer guard.unlock(self.io);
        guard.value.calls.print(testing.allocator, "{?d}|{s}|{s}|{s};", .{ peer, ui, name, args }) catch unreachable;
        if (guard.value.targets == 0) return null;
        guard.value.handler = handler;
        const id = guard.value.next;
        guard.value.next += 1;
        return .{ .id = id, .targets = guard.value.targets };
    }

    fn cancel(ctx: *anyopaque, id: u32) void {
        const self: *FakeUiCore = @ptrCast(@alignCast(ctx));
        const guard = self.state.lock(self.io);
        defer guard.unlock(self.io);
        guard.value.cancelled.append(testing.allocator, id) catch unreachable;
    }

    fn list(_: *anyopaque, arena: Allocator) Allocator.Error![]const Core.AttachedUi {
        return arena.dupe(Core.AttachedUi, &.{
            .{
                .serial = 3,
                .name = "nvim",
                .actions = &.{ "cursor", "diagnostics" },
                .accept = &.{ "text/markdown", "text/*" },
            },
            .{ .serial = 5, .name = "tui" },
        });
    }

    fn deinit(self: *FakeUiCore) void {
        self.state.inner.calls.deinit(testing.allocator);
        self.state.inner.cancelled.deinit(testing.allocator);
        self.* = undefined;
    }

    /// Waits until a call has a handler, then delivers `result` to it.
    fn deliver(self: *FakeUiCore, result: Core.UiResult) !void {
        const handler = for (0..2000) |_| {
            {
                const guard = self.state.lock(self.io);
                defer guard.unlock(self.io);
                if (guard.value.handler) |found| break found;
            }
            try Io.sleep(self.io, .fromMilliseconds(1), .awake);
        } else return error.Timeout;
        var ended: EndedEvent = .{ .io = self.io };
        try handler.deliver(handler.ctx, result, ended.callback());
        ended.event.waitUncancelable(self.io);
    }

    fn cancelledIds(self: *FakeUiCore) []const u32 {
        const guard = self.state.lock(self.io);
        defer guard.unlock(self.io);
        return guard.value.cancelled.items;
    }
};

test "jig.ui.action validates name/args and forwards invoking peer" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var fake: FakeUiCore = .{ .io = io };
        defer fake.deinit();

        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        t.host.core = fake.coreHooks();

        try t.loadClean(
            \\local call = jig.ui.action("tui.open_editor", { path = "init.lua" })
            \\assert(type(call) == "table" and call.id == 1)
            \\assert(jig.ui.action("tui.suspend").id == 2)
            \\assert(jig.ui.action("tui.open_editor", nil, { ui = 9 }))
            \\jig.action {
            \\  name = "edit.cfg",
            \\  label = "Edit",
            \\  ui = "tui",
            \\  execute = function()
            \\    assert(jig.ui.action("tui.open_editor", { path = "a.lua" }))
            \\  end,
            \\}
        );
        const caller = t.host.caller();
        try callActionFrom(&t, caller.lookup.?(caller.ctx, "edit.cfg").?, "", 7);
        try testing.expectEqualStrings(
            "null|tui|open_editor|{\"path\":\"init.lua\"};null|tui|suspend|;9|tui|open_editor|;" ++
                "7|tui|open_editor|{\"path\":\"a.lua\"};",
            fake.state.inner.calls.items,
        );

        fake.state.inner.targets = 0;
        try t.loadClean(
            \\local call, err = jig.ui.action("tui.nope")
            \\assert(call == nil and err:find("tui.nope", 1, true), err)
        );

        const invalid = [_][]const u8{
            "jig.ui.action(1)",
            "jig.ui.action('no_dot')",
            "jig.ui.action('.action')",
            "jig.ui.action('tui.')",
            "jig.ui.action('tui..a')",
            "jig.ui.action('tui.ok', 'bad')",
            "jig.ui.action('tui.ok', nil, 1)",
            "jig.ui.action('tui.ok', nil, { ui = 'x' })",
            "jig.ui.action('tui.ok', nil, { execute = 1 })",
            "jig.ui.action('tui.ok', nil, { other = 1 })",
        };
        for (invalid) |code| {
            const before = t.host.notices.items.len;
            try t.load(code);
            try testing.expect(t.host.notices.items.len > before);
        }
    }
}

test "a tool iterates the results of a UI action in arrival order" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var fake: FakeUiCore = .{ .io = io, .state = .init(.{ .targets = 2 }) };
        defer fake.deinit();
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        t.host.core = fake.coreHooks();
        try t.loadClean(
            \\jig.tool {
            \\  name = "where",
            \\  advance = function()
            \\    local seen = {}
            \\    for r in assert(jig.ui.action("nvim.cursor")):results() do
            \\      seen[#seen + 1] = r.name .. r.ui .. ":" .. (r.error or tostring(r.result.line))
            \\    end
            \\    return table.concat(seen, ",")
            \\  end,
            \\}
        );
        const Check = struct {
            fn run(host: *TestHost, out: *tools.Result) void {
                out.* = host.call("where", "{}");
            }
        };
        var answer: tools.Result = .{ .text = "unset", .is_error = false };
        var waiting = try io.concurrent(Check.run, .{ &t, &answer });
        try fake.deliver(.{ .call = 1, .ui = 3, .name = "nvim", .outcome = .{ .result = "{\"line\":4}" } });
        try fake.deliver(.{ .call = 1, .ui = 5, .name = "nvim", .outcome = .{ .err = "detached" } });
        waiting.await(io);
        try testing.expectEqualStrings("nvim3:4,nvim5:detached", answer.text);
        try testing.expectEqual(0, fake.cancelledIds().len);
    }
}

test "leaving the loop over the results of a UI action cancels the call" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var fake: FakeUiCore = .{ .io = io, .state = .init(.{ .targets = 2 }) };
        defer fake.deinit();
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        t.host.core = fake.coreHooks();
        try t.loadClean(
            \\jig.tool {
            \\  name = "first",
            \\  advance = function()
            \\    for r in assert(jig.ui.action("nvim.cursor")):results() do return tostring(r.ui) end
            \\  end,
            \\}
        );
        const Check = struct {
            fn run(host: *TestHost, out: *tools.Result) void {
                out.* = host.call("first", "{}");
            }
        };
        var answer: tools.Result = .{ .text = "unset", .is_error = false };
        var waiting = try io.concurrent(Check.run, .{ &t, &answer });
        try fake.deliver(.{ .call = 1, .ui = 3, .name = "nvim", .outcome = .{ .result = "" } });
        waiting.await(io);
        try testing.expectEqualStrings("3", answer.text);
        try testing.expectEqualSlices(u32, &.{1}, fake.cancelledIds());
        try fake.deliver(.{ .call = 1, .ui = 5, .name = "nvim", .outcome = .{ .result = "1" } });
    }
}

test "a stopped wait for the results of a UI action cancels the call" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var fake: FakeUiCore = .{ .io = io };
        defer fake.deinit();
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        t.host.core = fake.coreHooks();
        try t.loadClean(
            \\jig.tool {
            \\  name = "hold",
            \\  advance = function()
            \\    for _ in assert(jig.ui.action("nvim.cursor")):results() do end
            \\  end,
            \\}
        );
        const Check = struct {
            fn run(host: *TestHost, out: *tools.Result) void {
                out.* = host.call("hold", "{}");
            }
        };
        var answer: tools.Result = .{ .text = "unset", .is_error = false };
        var waiting = try io.concurrent(Check.run, .{ &t, &answer });
        for (0..2000) |_| {
            const started = blk: {
                const guard = fake.state.lock(io);
                defer guard.unlock(io);
                break :blk guard.value.handler != null;
            };
            if (started) break;
            try Io.sleep(io, .fromMilliseconds(1), .awake);
        }
        t.dir.abort.set(io);
        waiting.await(io);
        t.dir.abort.reset();
        try testing.expect(answer.is_error);
        try testing.expectEqualSlices(u32, &.{1}, fake.cancelledIds());
    }
}

test "cancelling a UI action wakes a waiting call:results() loop" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var fake: FakeUiCore = .{ .io = io };
        defer fake.deinit();
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        t.host.core = fake.coreHooks();
        try t.loadClean(
            \\jig.tool {
            \\  name = "wait_cancel",
            \\  advance = function()
            \\    pending_call = assert(jig.ui.action("nvim.cursor"))
            \\    local n = 0
            \\    for _ in pending_call:results() do n = n + 1 end
            \\    return "done:" .. n
            \\  end,
            \\}
        );
        const Check = struct {
            fn run(host: *TestHost, out: *tools.Result) void {
                out.* = host.call("wait_cancel", "{}");
            }
        };
        var answer: tools.Result = .{ .text = "unset", .is_error = false };
        var waiting = try io.concurrent(Check.run, .{ &t, &answer });
        for (0..2000) |_| {
            const started = blk: {
                const guard = fake.state.lock(io);
                defer guard.unlock(io);
                break :blk guard.value.handler != null;
            };
            if (started) break;
            try Io.sleep(io, .fromMilliseconds(1), .awake);
        }
        try t.loadClean("pending_call:cancel()");
        waiting.await(io);
        try testing.expect(!answer.is_error);
        try testing.expectEqualStrings("done:0", answer.text);
        try testing.expectEqualSlices(u32, &.{1}, fake.cancelledIds());
    }
}

test "concurrent call:results() waits on the same call handle fail" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var fake: FakeUiCore = .{ .io = io };
        defer fake.deinit();
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        t.host.core = fake.coreHooks();
        try t.loadClean(
            \\jig.tool {
            \\  name = "first_wait",
            \\  advance = function()
            \\    shared_call = assert(jig.ui.action("nvim.cursor"))
            \\    for r in shared_call:results() do return tostring(r.ui) end
            \\    return "empty"
            \\  end,
            \\}
            \\jig.tool {
            \\  name = "second_wait",
            \\  advance = function()
            \\    for _ in shared_call:results() do end
            \\    return "ok"
            \\  end,
            \\}
        );
        const Check = struct {
            fn run(host: *TestHost, name: []const u8, out: *tools.Result) void {
                out.* = host.call(name, "{}");
            }
        };
        var first_answer: tools.Result = .{ .text = "unset", .is_error = false };
        var first = try io.concurrent(Check.run, .{ &t, "first_wait", &first_answer });
        for (0..2000) |_| {
            const started = blk: {
                const guard = fake.state.lock(io);
                defer guard.unlock(io);
                break :blk guard.value.handler != null;
            };
            if (started) break;
            try Io.sleep(io, .fromMilliseconds(1), .awake);
        }
        const second_answer = t.call("second_wait", "{}");
        try testing.expect(second_answer.is_error);
        try testing.expect(std.mem.find(u8, second_answer.text, "already waiting") != null);
        try fake.deliver(.{ .call = 1, .ui = 3, .name = "nvim", .outcome = .{ .result = "1" } });
        first.await(io);
        try testing.expectEqualStrings("3", first_answer.text);
    }
}

test "the execute function of a UI action runs for each result" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var fake: FakeUiCore = .{ .io = io, .state = .init(.{ .targets = 2 }) };
        defer fake.deinit();
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        t.host.core = fake.coreHooks();
        try t.loadClean(
            \\heard = {}
            \\jig.ui.action("nvim.cursor", nil, {
            \\  execute = function(_, r) heard[#heard + 1] = r.ui .. "=" .. tostring(r.result or r.error) end,
            \\})
        );
        try fake.deliver(.{ .call = 1, .ui = 3, .name = "nvim", .outcome = .{ .result = "true" } });
        try fake.deliver(.{ .call = 1, .ui = 5, .name = "nvim", .outcome = .{ .err = "busy" } });
        try t.loadClean("assert(table.concat(heard, ',') == '3=true,5=busy', table.concat(heard, ','))");
    }
}

test "jig.ui.list returns the attached UIs with their actions and accepted MIME types" {
    var fake: FakeUiCore = .{ .io = testing.io };
    defer fake.deinit();
    var t: TestHost = undefined;
    try t.init(testing.io, .{});
    defer t.deinit();
    t.host.core = fake.coreHooks();
    try t.loadClean(
        \\local uis = jig.ui.list()
        \\assert(#uis == 2)
        \\assert(uis[1].id == 3 and uis[1].name == "nvim")
        \\assert(#uis[1].actions == 2 and uis[1].actions[2] == "diagnostics")
        \\assert(#uis[1].accept == 2 and uis[1].accept[2] == "text/*")
        \\assert(uis[2].id == 5 and uis[2].name == "tui" and #uis[2].actions == 0 and #uis[2].accept == 0)
    );
}

/// Records the dialogs that a host opens and closes.
const FakeDialoger = struct {
    const Data = struct {
        arena: std.heap.ArenaAllocator = .init(testing.allocator),
        next: u32 = 1,
        opened: std.ArrayList(dialogs.Dialog) = .empty,
        closed: std.ArrayList(u32) = .empty,
    };

    io: Io,
    state: Locked(Data) = .init(.{}),

    fn coreHooks(self: *FakeDialoger) Host.CoreHooks {
        return .{ .ctx = self, .open_dialog = open, .close_dialog = close };
    }

    fn open(ctx: *anyopaque, dialog: dialogs.Dialog, _: dialogs.Handler) Allocator.Error!u32 {
        const self: *FakeDialoger = @ptrCast(@alignCast(ctx));
        const guard = self.state.lock(self.io);
        defer guard.unlock(self.io);
        var copy = try dialog.dupe(guard.value.arena.allocator());
        copy.id = guard.value.next;
        guard.value.next += 1;
        try guard.value.opened.append(guard.value.arena.allocator(), copy);
        return copy.id;
    }

    fn close(ctx: *anyopaque, id: u32) void {
        const self: *FakeDialoger = @ptrCast(@alignCast(ctx));
        const guard = self.state.lock(self.io);
        defer guard.unlock(self.io);
        guard.value.closed.append(guard.value.arena.allocator(), id) catch {}; // ziglint-ignore: Z026
    }

    fn deinit(self: *FakeDialoger) void {
        self.state.inner.arena.deinit();
        self.* = undefined;
    }

    fn last(self: *FakeDialoger) dialogs.Dialog {
        const guard = self.state.lock(self.io);
        defer guard.unlock(self.io);
        return guard.value.opened.items[guard.value.opened.items.len - 1];
    }

    fn openedCount(self: *FakeDialoger) usize {
        const guard = self.state.lock(self.io);
        defer guard.unlock(self.io);
        return guard.value.opened.items.len;
    }

    fn closedContains(self: *FakeDialoger, id: u32) bool {
        const guard = self.state.lock(self.io);
        defer guard.unlock(self.io);
        return std.mem.findScalar(u32, guard.value.closed.items, id) != null;
    }
};

/// The answer that chooses option `index` of a dialog's one question.
fn pickOption(comptime index: u32) dialogs.Answer {
    return .{ .chosen = &.{&.{.{ .index = index }}} };
}

fn deliver(t: *TestHost, reply: dialogs.Reply) void {
    var ended: EndedEvent = .{ .io = t.dir.tmp.io };
    const handler = t.host.dialogHandler();
    handler.deliver(handler.ctx, reply, ended.callback()) catch return;
    ended.event.waitUncancelable(ended.io);
}

test "a dialog function waits for a command while other Lua code runs" {
    var t: TestHost = undefined;
    try t.init(testing.io, .{});
    defer t.deinit();
    var fake: FakeDialoger = .{ .io = testing.io };
    defer fake.deinit();
    t.host.core = fake.coreHooks();
    var gate: CommandGate = undefined;
    try gate.init(&t);
    defer gate.deinit();
    try t.loadClean(
        \\jig.ui.dialog { items = { { text = "Sure?", options = { "Yes", "No" } } }, execute = function(_, answer)
        \\  result = answer[1] == "Yes" and jig.exec(gate).code
        \\end }
    );
    const yes: dialogs.Reply = .{ .id = 1, .answer = pickOption(0) };
    var answering = try testing.io.concurrent(deliver, .{ &t, yes });
    try gate.open(&t);
    answering.await(testing.io);
    try t.loadClean("assert(result == 0, result)");
    try testing.expectEqual(@as(usize, 0), fake.state.inner.closed.items.len);
}

test "dialogs preserve non-UTF-8 text and item values" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        var fake: FakeDialoger = .{ .io = io };
        defer fake.deinit();
        t.host.core = fake.coreHooks();

        try t.loadClean(
            \\jig.ui.dialog {
            \\  items = { {
            \\    header = "t\xff",
            \\    text = "q\xff",
            \\    options = {
            \\      "a\xff",
            \\      { label = "b\xff", detail = "d\xff" },
            \\      { label = "c", input = { value = "v\xff", placeholder = "p\xff" } },
            \\    },
            \\  } },
            \\  execute = function(_, answer) picked = answer[1] end,
            \\}
        );
        const question = fake.state.inner.opened.items[0].questions[0];
        try testing.expectEqualStrings("t\u{FFFD}", question.header);
        try testing.expectEqualStrings("q\u{FFFD}", question.text.text);
        try testing.expectEqualStrings("a\u{FFFD}", question.options[0].label);
        try testing.expectEqualStrings("b\u{FFFD}", question.options[1].label);
        try testing.expectEqualStrings("d\u{FFFD}", question.options[1].detail);
        try testing.expectEqualStrings("v\u{FFFD}", question.options[2].input.?.value);
        try testing.expectEqualStrings("p\u{FFFD}", question.options[2].input.?.placeholder);
        deliver(&t, .{ .id = 1, .answer = pickOption(1) });
        try t.loadClean("assert(picked == 'b\\xff')");
    }
}

test "a dialog that jig cannot read is an error that says why" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        var fake: FakeDialoger = .{ .io = io };
        defer fake.deinit();
        t.host.core = fake.coreHooks();
        const wrong = [_]struct { []const u8, []const u8 }{
            .{
                "jig.ui.dialog { items = { { options = { true } } } }",
                "jig.ui.dialog: items[1].options[1] must be a string or a table",
            },
            .{
                "jig.ui.dialog { items = { { text = true, options = {} } } }",
                "jig.ui.dialog: items[1].text must be a string, a span, or a list of spans",
            },
            .{
                "jig.ui.dialog { items = { { options = {} } }, execute = 1 }",
                "jig.ui.dialog: execute must be a function",
            },
            .{ "jig.ui.dialog {}", "jig.ui.dialog: items is required" },
            .{ "jig.ui.dialog { items = {} }", "jig.ui.dialog: items must not be empty" },
            .{ "jig.ui.dialog { items = { { options = {} }, 2 } }", "jig.ui.dialog: items[2] must be a table" },
            .{ "jig.ui.dialog { items = { {} } }", "jig.ui.dialog: items[1].options is required" },
            .{ "jig.ui.dialog { items = { {} }, activity = true }", "jig.ui.dialog: activity must be a string" },
            .{
                "jig.ui.dialog { items = { { options = { { label = 'a', input = 1 } } } } }",
                "jig.ui.dialog: items[1].options[1].input must be a boolean or a table",
            },
            .{
                "jig.ui.dialog { items = { { options = { 'a' }, selected = 2 } } }",
                "jig.ui.dialog: items[1]: selected must be the number of an option",
            },
            .{
                "jig.ui.dialog { items = { { options = { 'a' }, selected = { 1, 0 } } } }",
                "jig.ui.dialog: items[1]: selected must be the number of an option",
            },
            .{
                "jig.ui.dialog { items = { { options = { { label = 'a', details = 'b' } } } } }",
                "jig.ui.dialog: items[1].options[1]: unknown field details",
            },
            .{ "jig.ui.action('tui.x', nil, { id = 1 })", "jig.ui.action: unknown field id" },
            .{
                "local d = jig.ui.dialog { items = { { options = { 'a' } } } }; d.id = -1; d:close()",
                "the handle of a dialog is needed, as in dialog:close()",
            },
            .{
                "local d = jig.ui.dialog { items = { { options = { 'a' } } } }; d.id = 1.5; d:close()",
                "the handle of a dialog is needed, as in dialog:close()",
            },
        };
        for (wrong) |case| {
            try t.load(case[0]);
            if (!std.mem.endsWith(u8, t.lastNotice(), case[1])) {
                std.debug.print("got: {s}\n", .{t.lastNotice()});
                return error.TestUnexpectedResult;
            }
        }
        try testing.expectEqual(@as(usize, 2), fake.state.inner.opened.items.len);
    }
}

test "the dialogs answer through their function once" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        var fake: FakeDialoger = .{ .io = io };
        defer fake.deinit();
        t.host.core = fake.coreHooks();

        try t.loadClean(
            \\answers = { count = 0 }
            \\jig.ui.dialog {
            \\  items = { { options = { "a", { label = "b", value = "bee" } } } },
            \\  execute = function(_, answer)
            \\    answers.picked = answer[1]
            \\    answers.count = answers.count + 1
            \\  end,
            \\}
            \\jig.ui.dialog {
            \\  items = { { options = { { label = "Name", input = true } } } },
            \\  execute = function(_, answer) answers.typed = answer[1] end,
            \\}
            \\jig.ui.dialog {
            \\  items = { { options = { "c" } } },
            \\  execute = function(_, answer) answers.cancelled = answer == nil end,
            \\}
            \\jig.ui.dialog {
            \\  items = { {
            \\    multiple = true,
            \\    options = { "x", { label = "y", value = 2 }, { label = "Other", input = true } },
            \\  } },
            \\  execute = function(_, answer) answers.many = table.concat(answer[1], ",") end,
            \\}
            \\jig.ui.dialog {
            \\  items = {
            \\    { options = { "red", "blue" } },
            \\    { options = { "S", "M" }, multiple = true },
            \\    { options = { "late" } },
            \\  },
            \\  execute = function(_, answer)
            \\    answers.color, answers.sizes, answers.late = answer[1], #answer[2], answer[3]
            \\  end,
            \\}
            \\jig.ui.dialog {
            \\  items = { { options = { "e" } } },
            \\  execute = function(_, answer) answers.oob = answer[1] == nil end,
            \\}
        );
        deliver(&t, .{ .id = 1, .answer = pickOption(1) });
        deliver(&t, .{ .id = 2, .answer = .{ .chosen = &.{&.{.{ .index = 0, .text = "Ann" }}} } });
        deliver(&t, .{ .id = 3, .answer = .cancel });
        deliver(&t, .{ .id = 4, .answer = .{ .chosen = &.{
            &.{ .{ .index = 1 }, .{ .index = 0 }, .{ .index = 2, .text = "z" } },
        } } });
        deliver(&t, .{ .id = 5, .answer = .{ .chosen = &.{
            &.{.{ .index = 1 }},
            &.{ .{ .index = 0 }, .{ .index = 1 } },
        } } });
        deliver(&t, .{ .id = 6, .answer = pickOption(std.math.maxInt(u32)) });
        try t.loadClean(
            \\assert(answers.picked == 'bee' and answers.typed == 'Ann' and answers.cancelled)
            \\assert(answers.many == '2,x,z', answers.many)
            \\assert(answers.color == 'blue' and answers.sizes == 2 and answers.late == nil)
            \\assert(answers.oob)
        );
        deliver(&t, .{ .id = 1, .answer = pickOption(0) });
        try t.loadClean("assert(answers.count == 1 and answers.picked == 'bee')");
        try testing.expectEqual(@as(usize, 0), fake.state.inner.closed.items.len);

        try t.loadClean("local d = jig.ui.dialog { items = { { options = { 'note' } } } }; d:close(); d:close()");
        try testing.expectEqualDeep(@as([]const u32, &.{7}), fake.state.inner.closed.items);
    }
}

test "a dialog's function gets the context of the agent that opened the dialog" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        var fake: FakeDialoger = .{ .io = io };
        defer fake.deinit();
        const Agents = struct {
            const def: agents.Definition = .{ .name = "default", .description = "" };

            fn metadata(_: *anyopaque, arena: Allocator, id: []const u8) Allocator.Error!?tools.Context.Metadata {
                if (!std.mem.eql(u8, id, "s/2")) return null;
                return .{ .agent = &def, .agent_id = try arena.dupe(u8, "s/2"), .parent = "s", .cwd = "/work/child" };
            }
        };
        t.host.core = fake.coreHooks();
        t.host.core.agent_metadata = Agents.metadata;
        try t.loadClean(
            \\jig.tool { name = "ask", advance = function()
            \\  jig.ui.dialog {
            \\    items = { { options = { "a" } } },
            \\    execute = function(ctx) seen = ctx.agent and ctx.agent.id end,
            \\  }
            \\  return "asked"
            \\end }
        );
        t.dir.metadata.agent_id = "s/2";
        try testing.expectEqualStrings("asked", t.call("ask", "{}").text);
        deliver(&t, .{ .id = 1, .answer = pickOption(0) });
        try t.host.vm.run("assert(seen == 's/2', tostring(seen))", "=test");
    }
}

test "a dialog opened by an action or a timer names no waiting agent and keeps the context" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        var fake: FakeDialoger = .{ .io = io };
        defer fake.deinit();
        const Agents = struct {
            const def: agents.Definition = .{ .name = "default", .description = "" };

            fn metadata(_: *anyopaque, arena: Allocator, id: []const u8) Allocator.Error!?tools.Context.Metadata {
                if (!std.mem.eql(u8, id, "s/2")) return null;
                return .{ .agent = &def, .agent_id = try arena.dupe(u8, "s/2"), .parent = "s", .cwd = "/work/child" };
            }
        };
        t.host.core = fake.coreHooks();
        t.host.core.agent_metadata = Agents.metadata;
        var waiter: TestNoticeWaiter = .{ .io = io };
        t.host.sink = .{ .ctx = &waiter, .send = TestNoticeWaiter.send };
        try t.loadClean(
            \\jig.action { name = "demo.pick", label = "Pick", execute = function()
            \\  jig.ui.dialog {
            \\    items = { { options = { "a" } } },
            \\    execute = function(ctx)
            \\      seen = ctx.agent and ctx.agent.id
            \\      jig.ui.dialog { items = { { options = { "b" } } } }
            \\      ctx.after(0.01, function()
            \\        jig.ui.dialog { items = { { options = { "c" } } } }
            \\        jig.notify("fired")
            \\      end)
            \\    end,
            \\  }
            \\end }
        );
        const caller = t.host.caller();
        var ended: EndedEvent = .{ .io = io };
        try caller.call(caller.ctx, caller.lookup.?(caller.ctx, "demo.pick").?, "", null, "s/2", ended.doneCallback());
        try ended.event.wait(io);
        try testing.expectEqualStrings("", fake.last().agent);

        deliver(&t, .{ .id = 1, .answer = pickOption(0) });
        try t.host.vm.run("assert(seen == 's/2', tostring(seen))", "=test");
        try waiter.waitInfos(1);
        try testing.expectEqual(3, fake.openedCount());
        for (fake.state.inner.opened.items) |dialog| try testing.expectEqualStrings("", dialog.agent);
    }
}

test "a tool waits for the answers of its dialogs" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        var fake: FakeDialoger = .{ .io = io };
        defer fake.deinit();
        t.host.core = fake.coreHooks();
        try t.loadClean(
            \\heard = nil
            \\jig.tool {
            \\  name = "pick",
            \\  advance = function()
            \\    local letter = jig.ui.dialog({
            \\      items = { { options = { "a", { label = "b", value = "bee" } } } },
            \\      execute = function(_, answer) heard = answer[1] end,
            \\    }):wait()
            \\    local name = jig.ui.dialog({ items = { { options = { { label = "Name", input = true } } } } }):wait()
            \\    return tostring(letter[1]) .. " " .. tostring(name)
            \\  end,
            \\}
            \\jig.tool {
            \\  name = "hold",
            \\  advance = function()
            \\    return tostring(jig.ui.dialog({ items = { { text = "Go?", options = { "Yes" } } } }):wait())
            \\  end,
            \\}
        );
        const Check = struct {
            fn run(host: *TestHost, name: []const u8, out: *tools.Result) void {
                out.* = host.call(name, "{}");
            }
        };
        var answer: tools.Result = .{ .text = "unset", .is_error = false };
        var waiting = try io.concurrent(Check.run, .{ &t, "pick", &answer });
        for (0..2000) |_| {
            if (fake.openedCount() == 1) break;
            try Io.sleep(io, .fromMilliseconds(1), .awake);
        }
        deliver(&t, .{ .id = 1, .answer = pickOption(1) });
        for (0..2000) |_| {
            if (fake.openedCount() == 2) break;
            try Io.sleep(io, .fromMilliseconds(1), .awake);
        }
        deliver(&t, .{ .id = 2, .answer = .cancel });
        waiting.await(io);
        try testing.expectEqualStrings("bee nil", answer.text);
        try t.loadClean("assert(heard == 'bee')");

        waiting = try io.concurrent(Check.run, .{ &t, "hold", &answer });
        for (0..2000) |_| {
            if (fake.openedCount() == 3) break;
            try Io.sleep(io, .fromMilliseconds(1), .awake);
        }
        t.dir.abort.set(io);
        waiting.await(io);
        t.dir.abort.reset();
        try testing.expect(answer.is_error);
        try testing.expectEqualDeep(@as([]const u32, &.{3}), fake.state.inner.closed.items);
    }
}

test "without a core, a dialog is cancelled at once" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        try t.loadClean(
            \\local picked = "none"
            \\jig.ui.dialog { items = { { options = { "a" } } }, execute = function(_, answer) picked = answer end }
            \\assert(picked == nil)
        );
    }
}

test "the dialogs of jig send their semantic shape and activity to the UI" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        var fake: FakeDialoger = .{ .io = io };
        defer fake.deinit();
        t.host.core = fake.coreHooks();

        try t.loadClean(
            \\local yes = function() end
            \\jig.ui.dialog {
            \\  items = { { header = "T", options = { "a", "b" }, selected = 2 } },
            \\  activity = "Waiting for review",
            \\  execute = yes,
            \\}
            \\jig.ui.dialog { items = { { text = { "Really ", { "now", { bold = true } } }, options = { "Yes" } } } }
            \\jig.ui.dialog {
            \\  items = {
            \\    { options = { { label = "Name", input = { value = "v", placeholder = "p" } } } },
            \\    { options = { "x", "y", "z" }, multiple = true, selected = { 3, 1 } },
            \\  },
            \\  execute = yes,
            \\}
        );
        const opened = fake.state.inner.opened.items;
        try testing.expectEqual(@as(usize, 3), opened.len);
        try testing.expectEqualStrings("Waiting for review", opened[0].activity);
        try testing.expectEqualStrings("", opened[1].activity);
        const select = opened[0].questions[0];
        try testing.expectEqualStrings("T", select.header);
        try testing.expectEqual(@as(usize, 2), select.options.len);
        try testing.expectEqualStrings("b", select.options[1].label);
        try testing.expectEqualSlices(u32, &.{1}, select.selected);
        const confirm = opened[1].questions[0];
        try testing.expectEqualStrings("Really now", confirm.text.text);
        try testing.expect(confirm.text.runs[confirm.text.runs.len - 1].style.bold);
        const asked = opened[2].questions;
        try testing.expectEqual(@as(usize, 2), asked.len);
        try testing.expectEqualDeep(dialogs.Input{ .value = "v", .placeholder = "p" }, asked[0].options[0].input.?);
        try testing.expect(asked[1].multiple);
        try testing.expectEqualSlices(u32, &.{ 2, 0 }, asked[1].selected);
    }
}

test "tool_call hook returning a dialog awaits and applies its answer" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        var fake: FakeDialoger = .{ .io = io };
        defer fake.deinit();
        t.host.core = fake.coreHooks();
        try t.loadClean(
            \\jig.on("tool_call", function(_, call)
            \\  return jig.ui.dialog {
            \\    items = { { text = "Run " .. call.name .. "?", options = { "Yes", "No" } } },
            \\    execute = function(_, answer)
            \\      if not answer or answer[1] ~= "Yes" then return "the user said no" end
            \\    end,
            \\  }
            \\end)
        );
        const Check = struct {
            fn run(host: *TestHost, out: *tools.Result) void {
                out.* = host.call("nope", "{}");
            }
        };
        var answer: tools.Result = .{ .text = "unset", .is_error = false };
        var waiting = try io.concurrent(Check.run, .{ &t, &answer });
        for (0..2000) |_| {
            if (fake.openedCount() > 0) break;
            try Io.sleep(io, .fromMilliseconds(1), .awake);
        }
        deliver(&t, .{ .id = 1, .answer = .cancel });
        waiting.await(io);
        try testing.expectEqualStrings("the user said no", answer.text);
        try testing.expect(answer.is_error);

        var second = try io.concurrent(Check.run, .{ &t, &answer });
        for (0..2000) |_| {
            if (fake.openedCount() > 1) break;
            try Io.sleep(io, .fromMilliseconds(1), .awake);
        }
        deliver(&t, .{ .id = 2, .answer = pickOption(0) });
        second.await(io);
        try testing.expectEqualStrings("unknown tool: nope", answer.text);
    }
}

test "a dialog that a tool_call hook waits for blocks the call once unless it gave the answer to run" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        var fake: FakeDialoger = .{ .io = io };
        defer fake.deinit();
        t.host.core = fake.coreHooks();
        try t.loadClean(
            \\ran, answered = 0, 0
            \\act = { { text = "Act?", options = { "Yes", "No" } } }
            \\jig.tool { name = "act", advance = function() ran = ran + 1 return "acted" end }
            \\jig.on("tool_call", function(_, call)
            \\  if call.args.kind == "fails" then
            \\    return jig.ui.dialog {
            \\      items = act,
            \\      execute = function() answered = answered + 1 error("broken " .. call.args.key) end,
            \\    }
            \\  elseif call.args.kind == "bare" then
            \\    return jig.ui.dialog { items = act }
            \\  end
            \\  pending = jig.ui.dialog { items = act, execute = function() answered = answered + 1 end }
            \\  return pending
            \\end)
        );
        const Check = struct {
            fn run(host: *TestHost, args: []const u8, out: *tools.Result) void {
                out.* = host.call("act", args);
            }
        };
        const no_answer = "the dialog ended without an answer";
        const Case = struct { args: []const u8, event: ?dialogs.Reply, want: []const u8, ran: u32, answered: u32 };
        const cases = [_]Case{
            .{
                .args = "{\"kind\":\"fails\",\"key\":\"sk-1\"}",
                .event = .{ .id = 1, .answer = pickOption(0) },
                .want = no_answer,
                .ran = 0,
                .answered = 1,
            },
            .{ .args = "{}", .event = .{ .id = 2, .answer = .cancel }, .want = no_answer, .ran = 0, .answered = 2 },
            .{
                .args = "{\"kind\":\"bare\"}",
                .event = .{ .id = 3, .answer = pickOption(1) },
                .want = "acted",
                .ran = 1,
                .answered = 2,
            },
            .{ .args = "{}", .event = null, .want = no_answer, .ran = 1, .answered = 2 },
        };
        for (cases, 1..) |case, opened| {
            var answer: tools.Result = .{ .text = "unset", .is_error = false };
            var waiting = try io.concurrent(Check.run, .{ &t, case.args, &answer });
            for (0..2000) |_| {
                if (fake.openedCount() >= opened) break;
                try Io.sleep(io, .fromMilliseconds(1), .awake);
            }
            try testing.expectEqual(opened, fake.openedCount());
            if (case.event) |event| deliver(&t, event) else try t.loadClean("pending:close()");
            deliver(&t, .{ .id = @intCast(opened), .answer = .cancel });
            waiting.await(io);
            try testing.expectEqualStrings(case.want, answer.text);
            try testing.expectEqual(!std.mem.eql(u8, case.want, "acted"), answer.is_error);
            const check = try t.dir.arena().print(
                "assert(ran == {d} and answered == {d}, ran .. answered)",
                .{ case.ran, case.answered },
            );
            try t.loadClean(check);
        }
        try testing.expectEqual(1, t.host.notices.items.len);
        try testing.expectEqualStrings("the dialog of the hook init.lua:4 failed", t.host.notices.items[0].text);
    }
}

test "only a stop of the calling agent ends the wait of a tool_call hook for its dialog" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        var fake: FakeDialoger = .{ .io = io };
        defer fake.deinit();
        t.host.core = fake.coreHooks();
        try t.loadClean(
            \\jig.tool { name = "act", advance = function() return "acted" end }
            \\jig.on("tool_call", function()
            \\  return jig.ui.dialog { items = { { text = "Act?", options = { "Yes" } } } }
            \\end)
        );
        const Check = struct {
            fn run(host: *TestHost, out: *tools.Result) void {
                out.* = host.call("act", "{}");
            }
        };
        for ([_]bool{ false, true }, 1..) |stops, opened| {
            var answer: tools.Result = .{ .text = "unset", .is_error = false };
            var waiting = try io.concurrent(Check.run, .{ &t, &answer });
            for (0..2000) |_| {
                if (fake.openedCount() == opened) break;
                try Io.sleep(io, .fromMilliseconds(1), .awake);
            }
            try testing.expectEqual(opened, fake.openedCount());
            if (stops) t.dir.abort.set(io) else deliver(&t, .{
                .id = @intCast(opened),
                .answer = pickOption(0),
            });
            waiting.await(io);
            try testing.expectEqualStrings(if (stops) "interrupted by the user" else "acted", answer.text);
        }
        try testing.expectEqualDeep(@as([]const u32, &.{2}), fake.state.inner.closed.items);
        t.dir.abort.reset();
    }
}

test "a dialog opened by an agent_quiescent hook has no waiting agent" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        var fake: FakeDialoger = .{ .io = io };
        defer fake.deinit();
        t.host.core = fake.coreHooks();
        try t.loadClean(
            \\local function ask() jig.ui.dialog { items = { { text = "Act?", options = { "Yes" } } } } end
            \\jig.on("turn_end", ask)
            \\jig.on("agent_quiescent", ask)
        );
        const made = t.builder.registry();
        made.turnEnd(.{ .agent_id = "s1/2" }, null);
        try testing.expectEqualStrings("s1/2", fake.last().agent);
        made.agentQuiescent(.{ .agent_id = "s1/2" }, .completed, null, null);
        try testing.expectEqualStrings("", fake.last().agent);
    }
}

test "a dialog opened from a tool_call hook carries the calling agent id" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        var fake: FakeDialoger = .{ .io = io };
        defer fake.deinit();
        t.host.core = fake.coreHooks();
        try t.loadClean(
            \\jig.tool { name = "act", advance = function() return "acted" end }
            \\jig.on("tool_call", function()
            \\  return jig.ui.dialog { items = { { text = "Act?", options = { "Yes" } } } }
            \\end)
        );
        t.dir.metadata.agent_id = "s/2";
        const Check = struct {
            fn run(host: *TestHost, out: *tools.Result) void {
                out.* = host.call("act", "{}");
            }
        };
        var answer: tools.Result = .{ .text = "unset", .is_error = false };
        var waiting = try io.concurrent(Check.run, .{ &t, &answer });
        for (0..2000) |_| {
            if (fake.openedCount() == 1) break;
            try Io.sleep(io, .fromMilliseconds(1), .awake);
        }
        try testing.expectEqual(1, fake.openedCount());
        try testing.expectEqualStrings("s/2", fake.state.inner.opened.items[0].agent);
        deliver(&t, .{ .id = 1, .answer = pickOption(0) });
        waiting.await(io);
        try testing.expectEqualStrings("acted", answer.text);
    }
}

test "a tool_call hook that returns a dialog that already ended blocks the call" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        try t.loadClean(
            \\ran = false
            \\jig.tool { name = "act", advance = function() ran = true end }
            \\jig.on("tool_call", function(_, call)
            \\  local dialog = jig.ui.dialog {
            \\    items = { { text = "Act?", options = { "Yes" } } },
            \\    execute = function() end,
            \\  }
            \\  if call.args.close then dialog:close() end
            \\  return dialog
            \\end)
        );
        try testing.expectEqualStrings("the dialog ended without an answer", t.call("act", "{}").text);
        var fake: FakeDialoger = .{ .io = io };
        defer fake.deinit();
        t.host.core = fake.coreHooks();
        try testing.expectEqualStrings("the dialog ended without an answer", t.call("act", "{\"close\":true}").text);
        try t.loadClean("assert(not ran)");
    }
}

test "a dialog that a hook cannot wait for is closed and blocks the call" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        var fake: FakeDialoger = .{ .io = io };
        defer fake.deinit();
        t.host.core = fake.coreHooks();
        try t.loadClean(
            \\ran = false
            \\jig.tool { name = "act", advance = function() ran = true return "acted" end }
            \\jig.on("tool_call", function()
            \\  return jig.ui.dialog { items = { { text = "Act?", options = { "Yes" } } } }
            \\end)
        );
        const gpa = t.host.gpa;
        var failing: testing.FailingAllocator = .init(gpa, .{ .fail_index = 0 });
        t.host.gpa = failing.allocator();
        const blocked = t.call("act", "{}");
        t.host.gpa = gpa;
        try testing.expect(blocked.is_error);
        try testing.expectEqualStrings("out of memory", blocked.text);
        try testing.expectEqualSlices(u32, &.{1}, fake.state.inner.closed.items);
        deliver(&t, .{ .id = 1, .answer = pickOption(0) });
        try t.loadClean("assert(not ran)");
        try testing.expectEqual(null, t.host.awaitedBy(1));
    }
}

test "a turn hook stops when the agent of its turn stops" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        t.host.cwd = t.dir.root;
        try t.loadClean(
            \\jig.on("turn_start", function()
            \\  assert(jig.fs.write('started', '')); while true do end
            \\end)
        );
        const made = t.builder.registry();
        var agent: Latch = .{};
        const Start = struct {
            buffer: [256]u8 = undefined,
            len: usize = 0,

            const Self = @This();

            fn send(ctx: *anyopaque, _: tools.Notify.Level, text: []const u8) void {
                const self: *Self = @ptrCast(@alignCast(ctx));
                self.len = @min(text.len, self.buffer.len);
                @memcpy(self.buffer[0..self.len], text[0..self.len]);
            }

            fn run(self: *Self, hooks: *const registry.Registry, abort: *const Latch) void {
                hooks.turnStart(.{}, abort, .{ .ctx = self, .send = send });
            }
        };
        var failure: Start = .{};
        var running = try io.concurrent(Start.run, .{ &failure, &made, &agent });
        errdefer {
            agent.set(io);
            running.await(io);
        }
        try waitForFile(&t, "started");
        agent.set(io);
        running.await(io);
        try testing.expectStringEndsWith(failure.buffer[0..failure.len], "interrupted");
    }
}

test "a tool_call hook that catches the interrupt stops before its dialog" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        t.host.cwd = t.dir.root;
        var notices: Notices = .{};
        defer notices.deinit();
        var fake: FakeDialoger = .{ .io = io };
        defer fake.deinit();
        t.host.core = fake.coreHooks();
        try t.loadClean(
            \\ran = false
            \\jig.tool { name = "act", advance = function() ran = true end }
            \\jig.on("tool_call", function()
            \\  pcall(function()
            \\    assert(jig.fs.write('started', ''))
            \\    while true do end
            \\  end)
            \\  return jig.ui.dialog { items = { { text = "Act?", options = { "Yes" } } } }
            \\end)
        );
        const notify_sink = notices.sink();
        var ctx = t.dir.context();
        ctx.runtime = tools.Runtime.fromNotify(&notify_sink);
        const Caller = struct {
            reg: registry.Registry,
            ctx: tools.Context,
            arena: Allocator,
            result: tools.Result = .{ .text = "" },

            const Self = @This();

            fn run(self: *Self) void {
                self.result = self.reg.call(self.ctx, self.arena, "act", "{}");
            }
        };
        var caller: Caller = .{ .reg = t.builder.registry(), .ctx = ctx, .arena = t.dir.arena() };
        var running = try io.concurrent(Caller.run, .{&caller});
        errdefer {
            t.dir.abort.set(io);
            running.await(io);
        }
        try waitForFile(&t, "started");
        t.dir.abort.set(io);
        running.await(io);
        try testing.expect(caller.result.is_error);
        try testing.expectEqualStrings("not run: aborted by user", caller.result.text);
        try testing.expectEqual(0, notices.lines.items.len);
        try testing.expectEqual(0, fake.state.inner.opened.items.len);
        try testing.expectEqual(0, t.host.waits.inner.count());
        t.dir.abort.reset();
        try t.loadClean("assert(not ran)");
    }
}

test "a tool_call hook that times out reports TimedOut even when caught" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        t.host.vm.hook_cost = .fromMilliseconds(10);
        var notices: Notices = .{};
        defer notices.deinit();
        try t.loadClean(
            \\ran = false
            \\jig.tool { name = "act", advance = function() ran = true end }
            \\jig.on("tool_call", function()
            \\  pcall(function() while true do end end)
            \\end)
        );
        const notify_sink = notices.sink();
        var ctx = t.dir.context();
        ctx.runtime = tools.Runtime.fromNotify(&notify_sink);
        const blocked = t.builder.registry().call(ctx, t.dir.arena(), "act", "{}");
        try testing.expect(blocked.is_error);
        try testing.expectEqualStrings("not run: the hook init.lua:3 failed in tool_call", blocked.text);
        try testing.expectEqual(1, notices.lines.items.len);
        try testing.expectEqualStrings(
            "the hook init.lua:3 failed in tool_call: TimedOut",
            notices.lines.items[0].text,
        );
        try t.loadClean("assert(not ran)");
    }
}

test "an answer that cannot be kept blocks the call" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        var answered: Io.Event = .unset;
        try t.host.waits.inner.put(t.host.gpa, 7, .{ .hook = "test", .answered = &answered });
        const gpa = t.host.gpa;
        var failing: testing.FailingAllocator = .init(gpa, .{ .fail_index = 0 });
        const Finish = struct {
            host: *Host,

            const Self = @This();

            fn body(vm: *lua.Vm, self: *Self) void {
                self.host.finishDialog(vm.state, 7, "the reason", true);
            }
        };
        var finish: Finish = .{ .host = t.host };
        var work: Host.Job = undefined;
        work.init(t.host, .task, null);
        defer work.deinit();
        t.host.gpa = failing.allocator();
        try t.host.runBody(&work, Finish, Finish.body, &finish);
        t.host.gpa = gpa;
        try testing.expectEqualStrings("out of memory", t.host.awaitDialog(t.dir.arena(), 7, &answered, null).?);
    }
}

test "a canceled wait for a dialog's answer stays canceled" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        var answered: Io.Event = .unset;
        try t.host.waits.inner.put(t.host.gpa, 7, .{ .hook = "test", .answered = &answered });
        const Waiter = struct {
            fn run(host: *Host, answer: *Io.Event, abort: *const Latch) error{Canceled}!void {
                _ = host.awaitDialog(testing.allocator, 7, answer, abort);
                try host.io.sleep(.fromSeconds(10), .awake);
            }
        };
        var waiting = try io.concurrent(Waiter.run, .{ t.host, &answered, &t.dir.abort });
        try testing.expectError(error.Canceled, waiting.cancel(io));
        try testing.expectEqual(0, t.host.waits.inner.count());
    }
}

test "without memory for a dialog reply, the delivery fails and the waiting hook gets a refusal" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        var answered: Io.Event = .unset;
        try t.host.waits.inner.put(t.host.gpa, 7, .{ .hook = "test", .answered = &answered });
        const gpa = t.host.gpa;
        var failing: testing.FailingAllocator = .init(gpa, .{ .fail_index = 0 });
        var ended: EndedEvent = .{ .io = io };
        const handler = t.host.dialogHandler();
        t.host.gpa = failing.allocator();
        const delivered = handler.deliver(handler.ctx, .{ .id = 7, .answer = pickOption(0) }, ended.callback());
        t.host.gpa = gpa;
        try testing.expectError(error.OutOfMemory, delivered);
        try testing.expect(!ended.event.isSet());
        try testing.expect(answered.isSet());
        try testing.expectEqualStrings("out of memory", t.host.awaitDialog(t.dir.arena(), 7, &answered, null).?);
    }
}

test "wrapper failing after calling wrapped tool stops without re-running" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        try t.loadClean(
            \\runs = {}
            \\local function mark(name) runs[#runs + 1] = name end
            \\jig.tool { name = "act", advance = function() mark("base") return "done" end }
            \\jig.tool { name = "act", advance = function(ctx, args) mark("middle") return "(" ..
            \\  ctx.tools.act.execute(args) .. ")" end }
            \\jig.tool { name = "act", advance = function(ctx, args)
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
}

test "the type definitions have an entry for every function of jig" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        inline for (functions) |entry| {
            try testing.expect(std.mem.find(u8, types, "\nfunction jig." ++ entry[0] ++ "(") != null);
        }
        inline for (json_functions) |entry| {
            try testing.expect(std.mem.find(u8, types, "\nfunction jig.json." ++ entry[0] ++ "(") != null);
        }
        inline for (ui_functions) |entry| {
            try testing.expect(std.mem.find(u8, types, "\nfunction jig.ui." ++ entry[0] ++ "(") != null);
        }
        inline for (ui_surfaces_functions) |entry| {
            try testing.expect(std.mem.find(u8, types, "\nfunction jig.ui.surfaces." ++ entry[0] ++ "(") != null);
        }
        try testing.expect(std.mem.find(u8, types, "\njig.ui.surfaces = ") != null);
        inline for (library.fs_functions) |entry| {
            try testing.expect(std.mem.find(u8, types, "\nfunction jig.fs." ++ entry[0] ++ "(") != null);
        }
        inline for (library.path_functions) |entry| {
            try testing.expect(std.mem.find(u8, types, "\nfunction jig.fs.path." ++ entry[0] ++ "(") != null);
        }
        try testing.expect(std.mem.find(u8, types, "\nfunction jig.exec(") != null);
        inline for (library.crypto_functions) |entry| {
            try testing.expect(std.mem.find(u8, types, "\nfunction jig.crypto." ++ entry[0] ++ "(") != null);
        }
        inline for (library.time_functions) |entry| {
            try testing.expect(std.mem.find(u8, types, "\nfunction jig.time." ++ entry[0] ++ "(") != null);
        }
        inline for (lua_store.functions) |entry| {
            try testing.expect(std.mem.find(u8, types, "\nfunction jig.store." ++ entry[0] ++ "(") != null);
        }
        inline for (models_functions) |entry| {
            try testing.expect(std.mem.find(u8, types, "\nfunction jig.models." ++ entry[0] ++ "(") != null);
        }
        inline for (.{ "start", "waitany", "all", "race", "timeout" }) |name| {
            try testing.expect(std.mem.find(u8, types, "\nfunction jig.async." ++ name ++ "(") != null);
        }
        try testing.expect(std.mem.find(u8, types, "\njig.fs = ") != null);
        try testing.expect(std.mem.find(u8, types, "\njig.fs.path = ") != null);
        try testing.expect(std.mem.find(u8, types, "\njig.crypto = ") != null);
        try testing.expect(std.mem.find(u8, types, "\njig.time = ") != null);
        try testing.expect(std.mem.find(u8, types, "\njig.async = ") != null);
        try testing.expect(std.mem.find(u8, types, "\njig.store = ") != null);
        try testing.expect(std.mem.find(u8, types, "\njig.jobs = ") != null);
        try testing.expect(std.mem.find(u8, types, "\njig.models = ") != null);
        try testing.expect(std.mem.find(u8, types, "\njig.json.null") != null);
        try testing.expect(std.mem.find(u8, types, "\njig.paths = ") != null);
        try testing.expect(std.mem.find(u8, types, "\njig.platform = ") != null);
        try testing.expect(std.mem.find(u8, types, "\n---@field actions? ") != null);
        try testing.expect(std.mem.find(u8, types, "\njig.tool.namespaces = ") != null);
        try testing.expect(std.mem.find(u8, types, "\njig.tools = ") != null);
        inline for (comptime @typeInfo(Host.Settings).@"struct".field_names) |name| {
            try testing.expect(std.mem.find(u8, types, "\njig." ++ name ++ " = ") != null);
        }

        var t: TestHost = undefined;
        try t.init(io, .{});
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
            \\for _ in pairs(jig.ui.surfaces) do count = count + 1 end
            \\assert(count == {d}, count)
            \\count = 0
            \\for _ in pairs(jig.fs) do count = count + 1 end
            \\assert(count == {d}, count)
            \\count = 0
            \\for _ in pairs(jig.fs.path) do count = count + 1 end
            \\assert(count == {d}, count)
            \\count = 0
            \\for _ in pairs(jig.crypto) do count = count + 1 end
            \\assert(count == {d}, count)
            \\count = 0
            \\for _ in pairs(jig.time) do count = count + 1 end
            \\assert(count == {d}, count)
            \\count = 0
            \\for _ in pairs(jig.store) do count = count + 1 end
            \\assert(count == {d}, count)
            \\count = 0
            \\for _ in pairs(jig.models) do count = count + 1 end
            \\assert(count == {d}, count)
            \\assert(jig.model == nil)
            \\count = 0
            \\for _ in pairs(jig.platform) do count = count + 1 end
            \\assert(count == 2, count)
        , .{
            functions.len + 15 + comptime @typeInfo(Host.Settings).@"struct".field_names.len - 2,
            json_functions.len + 1,
            ui_functions.len + 1,
            ui_surfaces_functions.len,
            library.fs_functions.len + 1,
            library.path_functions.len,
            library.crypto_functions.len,
            library.time_functions.len,
            lua_store.functions.len,
            models_functions.len + 1,
        }));
    }
}

test "jig.models.text asks for the agent of the callback that calls it" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        try t.loadClean(
            \\jig.tool { name = "ask", advance = function()
            \\  local reply, e = jig.models.text({ prompt = "hi" })
            \\  return reply and reply.text or e
            \\end }
        );
        const FakeModel = struct {
            agent: [16]u8 = undefined,
            agent_len: usize = 0,

            const Self = @This();

            fn chat(ctx: *anyopaque, _: Allocator, req: provider.ChatRequest) provider.ChatOutcome {
                const self: *Self = @ptrCast(@alignCast(ctx));
                const agent = req.agent orelse "";
                self.agent_len = @min(agent.len, self.agent.len);
                @memcpy(self.agent[0..self.agent_len], agent[0..self.agent_len]);
                return .{ .ok = .{ .text = "ok", .thinking = "", .finish = .stop, .model = "m", .usage = .{} } };
            }
        };
        var fake: FakeModel = .{};
        t.host.core = .{ .ctx = &fake, .chat = FakeModel.chat };
        t.dir.metadata.agent_id = "s/2";
        try testing.expectEqualStrings("ok", t.call("ask", "{}").text);
        try testing.expectEqualStrings("s/2", fake.agent[0..fake.agent_len]);
    }
}

test "jig.models.text sends its schema and returns the reply's data" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        try t.loadClean(
            \\jig.tool { name = "route", advance = function()
            \\  local schema = { type = "object", properties = { ids = { type = "array" } } }
            \\  local reply = assert(jig.models.text({ prompt = "hi", schema = schema }))
            \\  return reply.data.route .. #reply.data.ids .. reply.text
            \\end }
        );
        const FakeModel = struct {
            fn chat(_: *anyopaque, arena: Allocator, req: provider.ChatRequest) provider.ChatOutcome {
                const sent = req.schema orelse return .{ .err = "no schema" };
                if (std.mem.find(u8, sent, "\"ids\":{\"type\":\"array\"}") == null) return .{ .err = sent };
                const text = "{\"route\":\"wake\",\"ids\":[4,5]}";
                const data = std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{}) catch return .oom;
                return .{ .ok = .{
                    .text = text,
                    .data = data,
                    .thinking = "",
                    .finish = .stop,
                    .model = "m",
                    .usage = .{},
                } };
            }
        };
        var fake: FakeModel = .{};
        t.host.core = .{ .ctx = &fake, .chat = FakeModel.chat };
        try testing.expectEqualStrings("wake2{\"route\":\"wake\",\"ids\":[4,5]}", t.call("route", "{}").text);
    }
}

test "jig.models.text validates args, returns reply or nil+err, and yields for other hooks" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();

        try t.loadClean(
            \\local r, err = jig.models.text({ prompt = "hi" })
            \\assert(r == nil and err == "no session runs", tostring(err))
            \\assert(#jig.models.list() == 0)
            \\assert(not pcall(jig.models.text, "bad"))
            \\assert(not pcall(jig.models.text, {}))
            \\assert(not pcall(jig.models.text, { prompt = "a", messages = { { role = "user", text = "b" } } }))
            \\assert(not pcall(jig.models.text, { messages = {} }))
            \\assert(not pcall(jig.models.text, { messages = { { role = "system", text = "x" } } }))
            \\assert(not pcall(jig.models.text, { prompt = "a", thinking = "ultra" }))
            \\assert(not pcall(jig.models.text, { prompt = "a", max_output = 0 }))
            \\assert(not pcall(jig.models.text, { prompt = "a", timeout = -1 }))
            \\assert(not pcall(jig.models.text, { prompt = "a", schema = "object" }))
            \\assert(not pcall(jig.models.text, { prompt = "a", schema = { type = "array" } }))
            \\jig.tool { name = "ask", advance = function(_, args)
            \\  local reply, e = jig.models.text({
            \\    model = args.model,
            \\    system = "Be brief.",
            \\    messages = { { role = "user", text = args.prompt } },
            \\    thinking = "low",
            \\    max_output = 24,
            \\  })
            \\  if not reply then return "ERR:" .. e end
            \\  return reply.text .. "|" .. reply.finish .. "|" .. reply.model .. "|" .. tostring(reply.usage.output)
            \\end }
            \\jig.on("turn_start", function() ran_concurrent = true end)
        );

        const FakeModel = struct {
            const Self = @This();
            io: Io,
            entered: Io.Event = .unset,
            release: Io.Event = .unset,
            fail: bool = false,
            seen_max_output: ?u32 = null,
            seen_thinking: protocol.Level = .off,

            fn chat(ctx: *anyopaque, arena: Allocator, req: provider.ChatRequest) provider.ChatOutcome {
                const self: *Self = @ptrCast(@alignCast(ctx));
                self.seen_max_output = req.max_output;
                self.seen_thinking = req.thinking;
                self.entered.set(self.io);
                self.release.waitUncancelable(self.io);
                if (self.fail) return .{ .err = arena.dupe(u8, "rate limited") catch return .oom };
                return .{ .ok = .{
                    .text = arena.dupe(u8, "Short title") catch return .oom,
                    .thinking = "",
                    .finish = .stop,
                    .model = arena.dupe(u8, req.model orelse "cloud/small") catch return .oom,
                    .usage = .{ .input = 10, .output = 4 },
                } };
            }
        };

        var fake: FakeModel = .{ .io = io };
        t.host.core = .{ .ctx = &fake, .chat = FakeModel.chat };

        const CallRunner = struct {
            host: *TestHost,
            fn run(h: *TestHost) tools.Result {
                return h.call("ask", "{\"model\":\"cloud/tiny\",\"prompt\":\"hello\"}");
            }
        };
        var call_future = try io.concurrent(CallRunner.run, .{&t});
        fake.entered.waitUncancelable(io);
        t.made.turnStart(.{}, null, null);
        fake.release.set(io);
        const res = call_future.await(io);

        try testing.expect(!res.is_error);
        try testing.expectEqualStrings("Short title|stop|cloud/tiny|4", res.text);
        try testing.expectEqual(@as(?u32, 24), fake.seen_max_output);
        try testing.expectEqual(protocol.Level.low, fake.seen_thinking);
        try t.host.vm.run("assert(ran_concurrent == true)", "=check");

        fake.fail = true;
        const err_res = t.call("ask", "{\"prompt\":\"hello\"}");
        try testing.expect(!err_res.is_error);
        try testing.expectEqualStrings("ERR:rate limited", err_res.text);
    }
}

test "Lua tool and hook participate in an agent run" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        try t.loadClean(
            \\jig.tool { name = "add", description = "Adds.", advance = function(_, args)
            \\  jig.notify("adding")
            \\  return tostring(args.a + args.b)
            \\end }
            \\jig.on("step_start", function(_, event) table.insert(event.prompt.jig, "(lua)") end)
        );
        const made = t.builder.registry();

        var script: provider_testing.Scripted = .init(io, &.{
            .{ .calls = &.{provider_testing.toolCall("call-1", "add", "{\"a\":2,\"b\":3}")}, .finish = .tool_calls },
            .{ .text = &.{"five"} },
        });
        defer script.deinit();
        var log: protocol_testing.EventLog(protocol.Message) = .{ .io = io, .skip = protocol_testing.isState };
        defer log.deinit();
        const model: models.Entry = .{ .name = "model", .id = "provider/model", .provider = "fake", .max_output = 0 };
        const core = try Core.init(testing.allocator, io, .{
            .environ = .empty,
            .providers = &.{.{ .name = "fake", .provider = script.asProvider() }},
            .base_prompt = "system",
            .registry = &made,
            .models = (&model)[0..1],
            .model = 0,
            .cwd = "/work",
            .session_id = "s",
        });
        defer core.deinit();
        t.host.sink = core.notifier();
        try core.start();
        const link = try core.connect(log.deliveries(), null);
        defer link.close();

        try testing.expect(link.requests().send(.{ .id = 0, .method = .{ .attach = .{
            .version = protocol.version,
        } } }));
        try testing.expect(
            link.requests().send(
                .{ .id = 1, .method = .{ .subscribe = .{ .agent = try testing.allocator.dupe(u8, "s") } } },
            ),
        );
        try testing.expect(
            link.requests().send(
                .{ .id = 2, .method = .{ .prompt_send = .{
                    .agent = try testing.allocator.dupe(u8, "s"),
                    .text = try testing.allocator.dupe(u8, "go"),
                } } },
            ),
        );
        try log.waitForRunEnds(1);

        const first = script.requests.items[0];
        try testing.expectStringStartsWith(first.system, "<section name=\"jig\">\n# tools\n\n");
        try testing.expectStringEndsWith(first.system, "\n\n<section name=\"jig\">\nsystem\n(lua)\n</section>");
        try testing.expectEqual(tools.builtin_model_count + 1, first.tools.len);
        try testing.expectEqualStrings("add", first.tools[tools.builtin_model_count]);
        const second = script.requests.items[1];
        try testing.expectEqualStrings("5", second.messages[2].tool_result.text);

        const Tag = protocol_testing.EventLog(protocol.Message).Tag;
        try testing.expectEqualSlices(
            Tag,
            &.{
                .response,
                .response,
                .response,
                .agent_updated,
                .user_message,
                .reply_started,
                .tool_call,
                .reply_finished,
                .tool_started,
                .notice,
                .tool_result,
                .reply_started,
                .text_delta,
                .reply_finished,
                .agent_updated,
            },
            try log.tags(arena),
        );
        try testing.expectEqualStrings("adding", log.events.items[9].notice.text());
        try testing.expectEqual(protocol.Notice.Kind.info, log.events.items[9].notice.kind);
        try testing.expect(!log.events.items[10].tool_result.is_error);
    }
}

test "sandbox command function receives command and call, yields on wait, and stops on abandon" {
    var t: TestHost = undefined;
    try t.init(testing.io, .{});
    defer t.deinit();
    const arena = t.dir.arena();
    const ready = try Io.Dir.path.join(arena, &.{ t.dir.root, "ready" });
    const go = try Io.Dir.path.join(arena, &.{ t.dir.root, "go" });
    const sleep_ready = try Io.Dir.path.join(arena, &.{ t.dir.root, "sleep_ready" });

    try t.loadClean(try arena.print(
        \\jig.on("ui_attach", function(_, ui) ui.options.footer = {{ {{ "alive" }} }} end)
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
        \\        local res, err = jig.exec(
        \\          {{ "/bin/sh", "-c", cmd, "_", {f}, {f} }},
        \\          {{ timeout = 5 }}
        \\        )
        \\        if not res then return {{ "deny", {{ reason = "run failed: " .. tostring(err) }} }} end
        \\        return {{ "deny", {{ reason = res.stdout .. ":" .. tostring(run.call) }} }}
        \\      end
        \\      if run.args[1] == "sleep" then
        \\        local _, err = jig.exec(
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
    var live: runtime.Abandoned = .{};

    const with_call = (try judge.decide(
        judge.ctx,
        arena,
        function,
        .{ .command = "jj", .args = &.{"meta"}, .cwd = "/w", .call = 42 },
        "",
        &live,
    )).?;
    try testing.expectEqualStrings("jj:42", with_call.deny);
    for ([_]u64{ 0, std.math.maxInt(u64) }) |call_id| {
        const without_call = (try judge.decide(
            judge.ctx,
            arena,
            function,
            .{ .command = "jj", .args = &.{"meta"}, .cwd = "/w", .call = call_id },
            "",
            &live,
        )).?;
        try testing.expectEqualStrings("jj:nil", without_call.deny);
    }

    const waitFile = struct {
        fn wait(io: Io, path: []const u8) !void {
            for (0..300) |_| {
                if (Io.Dir.cwd().access(io, path, .{})) |_| return else |_| {}
                try io.sleep(.fromMilliseconds(10), .awake);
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
        runtime.Check{ .command = "jj", .args = &.{"wait"}, .cwd = "/w", .call = 7 },
        "",
        &live,
    });
    try waitFile(testing.io, ready);
    _ = try t.uiOptions();
    try Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = go, .data = "go" });
    try testing.expectEqualStrings("ok:7", (try waiting.await(testing.io)).?.deny);

    var sleep_arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer sleep_arena.deinit();
    var abandoned: runtime.Abandoned = .{};
    var sleeping = try testing.io.concurrent(Host.judgeRun, .{
        judge.ctx,
        sleep_arena.allocator(),
        function,
        runtime.Check{ .command = "jj", .args = &.{"sleep"}, .cwd = "/w", .call = 9 },
        "",
        &abandoned,
    });
    try waitFile(testing.io, sleep_ready);
    abandoned.set(testing.io);
    try testing.expectEqual(@as(?sandbox.Decision, null), try sleeping.await(testing.io));
}

test "sandbox command function can return a dialog with or without rules and closes it on abandon" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        var fake: FakeDialoger = .{ .io = io };
        defer fake.deinit();
        t.host.core = fake.coreHooks();
        const arena = t.dir.arena();

        try t.loadClean(
            \\jig.sandbox = {
            \\  commands = {
            \\    jj = function(_, run)
            \\      local mode = run.args[1]
            \\      if mode == "bad_rules" then
            \\        return { jig.ui.dialog { items = { { text = "Bad?", options = { "Yes" } } } }, "not-a-table" }
            \\      end
            \\      if mode == "bad_field" then
            \\        local dialog = jig.ui.dialog { items = { { text = "Bad?", options = { "Yes" } } } }
            \\        return { dialog, { unknown_key = true } }
            \\      end
            \\      local dialog = jig.ui.dialog {
            \\        items = { {
            \\          header = "Check " .. run.command,
            \\          options = { { label = "Allow", value = "allow" }, { label = "Deny", value = "deny" } },
            \\        } },
            \\        execute = function(_, answer)
            \\          if not answer or answer[1] ~= "allow" then return "denied by user" end
            \\        end,
            \\      }
            \\      if mode == "with_rules" then
            \\        return { dialog, { write = { allow = { "/w/.jj" } } } }
            \\      end
            \\      return dialog
            \\    end,
            \\  },
            \\}
        );

        const function = (try t.host.readSettings(arena, .{})).sandbox.?.commands[0].decision.function;
        const judge = t.host.judge();

        const RunDialog = struct {
            fn waitForWait(host: *Host, id: u32) !void {
                for (0..500) |_| {
                    const waiting = blk: {
                        const guard = host.waits.lock(host.io);
                        defer guard.unlock(host.io);
                        break :blk guard.value.contains(id);
                    };
                    if (waiting) return;
                    try host.io.sleep(.fromMilliseconds(2), .awake);
                }
                return error.TestUnexpectedResult;
            }

            fn waitOpen(f: *FakeDialoger, before: usize) !u32 {
                for (0..500) |_| {
                    if (f.openedCount() > before) return f.last().id;
                    try f.io.sleep(.fromMilliseconds(2), .awake);
                }
                return error.TestUnexpectedResult;
            }

            fn ask(
                host_test: *TestHost,
                f: *FakeDialoger,
                j: shims.Judge,
                fn_id: u32,
                mode: []const u8,
                answer: dialogs.Answer,
            ) !sandbox.Decision {
                const fn_io = host_test.host.io;
                var live: runtime.Abandoned = .{};
                var call_arena: std.heap.ArenaAllocator = .init(testing.allocator);
                defer call_arena.deinit();
                const before = f.openedCount();
                var task = try fn_io.concurrent(Host.judgeRun, .{
                    j.ctx,
                    call_arena.allocator(),
                    fn_id,
                    runtime.Check{ .command = "jj", .args = &.{mode}, .cwd = "/w" },
                    "",
                    &live,
                });
                const id = waitOpen(f, before) catch |err| {
                    _ = try task.await(fn_io);
                    return err;
                };
                deliver(host_test, .{ .id = id, .answer = answer });
                const decision = (try task.await(fn_io)).?;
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

        const plain_ok = try RunDialog.ask(&t, &fake, judge, function, "plain", pickOption(0));
        try testing.expectEqual(@as(usize, 0), plain_ok.rules.write.allow.len);
        const rules_ok = try RunDialog.ask(&t, &fake, judge, function, "with_rules", pickOption(0));
        try testing.expectEqualStrings("/w/.jj", rules_ok.rules.write.allow[0]);
        const rules_deny = try RunDialog.ask(&t, &fake, judge, function, "with_rules", pickOption(1));
        try testing.expectEqualStrings("denied by user", rules_deny.deny);
        const canceled = try RunDialog.ask(&t, &fake, judge, function, "plain", .cancel);
        try testing.expectEqualStrings("denied by user", canceled.deny);

        {
            var abandoned: runtime.Abandoned = .{};
            var call_arena: std.heap.ArenaAllocator = .init(testing.allocator);
            defer call_arena.deinit();
            const before = fake.openedCount();
            var task = try io.concurrent(Host.judgeRun, .{
                judge.ctx,
                call_arena.allocator(),
                function,
                runtime.Check{ .command = "jj", .args = &.{"plain"}, .cwd = "/w" },
                "",
                &abandoned,
            });
            const id = RunDialog.waitOpen(&fake, before) catch |err| {
                abandoned.set(io);
                _ = try task.await(io);
                return err;
            };
            try RunDialog.waitForWait(t.host, id);
            abandoned.set(io);
            try testing.expectEqual(@as(?sandbox.Decision, null), try task.await(io));
            try testing.expect(fake.closedContains(id));
            try testing.expectEqual(@as(usize, 0), t.host.waits.inner.count());
        }

        for ([_][]const u8{ "bad_rules", "bad_field" }) |mode| {
            var live: runtime.Abandoned = .{};
            const notices_before = t.host.notices.items.len;
            const opened_before = fake.openedCount();
            const decision = (try judge.decide(
                judge.ctx,
                arena,
                function,
                .{ .command = "jj", .args = &.{mode}, .cwd = "/w" },
                "",
                &live,
            )).?;
            try testing.expectStringStartsWith(decision.deny, "jig.sandbox.commands.jj");
            try testing.expectEqual(notices_before + 1, t.host.notices.items.len);
            try testing.expectEqual(opened_before + 1, fake.openedCount());
            try testing.expect(fake.closedContains(fake.last().id));
            try testing.expectEqual(@as(usize, 0), t.host.waits.inner.count());
        }
    }
}

test "ctx.history filters by kind and tool, slices by position or id, omits image bytes" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();

        const Source = struct {
            const Self = @This();
            entries: []const Journal.Snapshot,
            last_at: ?u32 = null,
            last_context: bool = false,
            last_agent: ?[]const u8 = null,
            last_script_visible: bool = false,
            fn read(
                ctx: *anyopaque,
                arena: Allocator,
                agent: ?[]const u8,
                query: Journal.HistoryQuery,
            ) Host.CoreHooks.HistoryError!?Journal.HistoryPage {
                const self: *Self = @ptrCast(@alignCast(ctx));
                self.last_agent = agent;
                self.last_script_visible = query.script_visible;
                if (agent) |target| if (!std.mem.eql(u8, target, "s1") and !std.mem.eql(u8, target, "/0")) return null;
                self.last_at = query.at;
                self.last_context = query.context;
                var out: std.ArrayList(Journal.Snapshot) = .empty;
                for (self.entries) |entry| {
                    if (query.context and entry.id < 5) continue;
                    try out.append(arena, entry);
                    if (query.at) |target| if (entry.id == target) break;
                }
                if (query.at) |target| {
                    if (out.items.len == 0 or out.items[out.items.len - 1].id != target) {
                        return .{ .entries = &.{}, .total = 0 };
                    }
                }
                return try Journal.filterAndSliceSnapshots(arena, out.items, query);
            }
        };

        const calls_read = [_]provider.ToolCall{.{ .id = "c1", .name = "read", .args_json = "{\"path\":\"a.png\"}" }};
        const calls_docs = [_]provider.ToolCall{.{ .id = "c2", .name = "docs__list", .args_json = "{}" }};
        const imgs = [_]Journal.Snapshot.Image{.{ .media_type = "image/png", .bytes = 1234 }};
        const entries = [_]Journal.Snapshot{
            .{ .id = 1, .agent = "s1", .time = 1000, .body = .{ .user = .{ .text = "first" } } },
            .{
                .id = 3,
                .agent = "s1",
                .time = 2000,
                .body = .{ .assistant = .{ .text = "reading", .thinking = "hmm", .calls = &calls_read } },
            },
            .{
                .id = 4,
                .agent = "s1",
                .time = 2500,
                .body = .{ .tool_result = .{
                    .call_id = "c1",
                    .text = "a.png: image/png",
                    .is_error = true,
                    .details = "{\"code\":2}",
                    .images = &imgs,
                } },
            },
            .{ .id = 5, .agent = "s1", .time = 3000, .body = .{ .summary = "earlier summary" } },
            .{ .id = 6, .agent = "s1", .time = 4000, .body = .{ .user = .{ .text = "Second Prompt" } } },
            .{
                .id = 7,
                .agent = "s1",
                .time = 5000,
                .body = .{ .assistant = .{ .text = "", .thinking = "", .calls = &calls_docs } },
            },
            .{
                .id = 8,
                .agent = "s1",
                .time = 5500,
                .body = .{ .tool_result = .{ .call_id = "c2", .text = "ok", .images = &.{} } },
            },
            .{
                .id = 9,
                .agent = "s1",
                .time = 6000,
                .body = .{ .post = .{ .name = "job_end", .text = "done", .origin = .jig } },
            },
        };
        var source: Source = .{ .entries = &entries };
        t.host.core = .{ .ctx = &source, .read_history = Source.read };

        try t.loadClean(
            \\outside = "unset"
            \\jig.on("ui_attach", function(ctx)
            \\  outside = jig.history()
            \\end)
            \\jig.tool { name = "check", advance = function(ctx)
            \\  local all, n = jig.history()
            \\  assert(n == 8 and #all == 8, "all: " .. tostring(n))
            \\  assert(all[1].id == "1" and all[1].kind == "user" and all[1].text == "first")
            \\  assert(all[1].agent == "s1" and all[1].time == 1.0)
            \\  assert(all[2].kind == "assistant" and all[2].thinking == "hmm" and all[2].calls[1].args.path == "a.png")
            \\  assert(all[3].kind == "tool_result" and all[3].call_id == "c1")
            \\  assert(all[3].is_error == true and all[3].details.code == 2)
            \\  local img = all[3].images[1]
            \\  assert(#all[3].images == 1 and img.media_type == "image/png" and img.bytes == 1234 and img.data == nil)
            \\  assert(all[4].kind == "summary" and all[4].text == "earlier summary")
            \\  assert(all[6].calls[1].name == "docs.list")
            \\  assert(#jig.history({ tool = "docs.list" }) == 2)
            \\  assert(all[7].images == nil and all[7].is_error == false and all[7].details == nil)
            \\  assert(all[8].kind == "post" and all[8].name == "job_end" and all[8].origin == "jig")
            \\
            \\  -- Kind filter and positions count after filter (positive and negative).
            \\  local u, un = jig.history({ kind = "user", from = -1 })
            \\  assert(un == 2 and #u == 1 and u[1].id == "6" and u[1].text == "Second Prompt")
            \\  local first_u, fun = jig.history({ kind = "user", from = 1, to = 1 })
            \\  assert(fun == 2 and #first_u == 1 and first_u[1].id == "1")
            \\
            \\  -- text, since (inclusive), until (exclusive), and limit.
            \\  local matched, mn = jig.history({ text = "second prompt" })
            \\  assert(mn == 1 and #matched == 1 and matched[1].id == "6")
            \\  local windowed, wn = jig.history({ since = 2.0, ["until"] = 5.0 })
            \\  assert(wn == 4 and #windowed == 4 and windowed[1].id == "3" and windowed[4].id == "6")
            \\  local tail2, t2n = jig.history({ limit = 2 })
            \\  assert(t2n == 8 and #tail2 == 2 and tail2[1].id == "8" and tail2[2].id == "9")
            \\  local head2, h2n = jig.history({ from = 2, limit = 2 })
            \\  assert(h2n == 8 and #head2 == 2 and head2[1].id == "3" and head2[2].id == "4")
            \\  local unlimited, uln = jig.history({ limit = false })
            \\  assert(uln == 8 and #unlimited == 8)
            \\
            \\  -- Kind list + tool filter (maps call_id to tool name across the branch).
            \\  local read_only, rn = jig.history({ tool = "read" })
            \\  assert(rn == 2 and #read_only == 2 and read_only[1].id == "3" and read_only[2].id == "4")
            \\  local read_res, rrn = jig.history({ kind = { "tool_result" }, tool = "read" })
            \\  assert(rrn == 1 and #read_res == 1 and read_res[1].id == "4")
            \\
            \\  -- from/to by entry id, including when from id is excluded by kind filter.
            \\  local since_u, sn = jig.history({ kind = "assistant", from = "6" })
            \\  assert(sn == 2 and #since_u == 1 and since_u[1].id == "7")
            \\  local span, spn = jig.history({ from = "3", to = "6" })
            \\  assert(spn == 8 and #span == 4 and span[1].id == "3" and span[4].id == "6")
            \\
            \\  -- at ends the branch at an older entry.
            \\  local older, on = jig.history({ at = "4" })
            \\  assert(on == 3 and #older == 3 and older[3].id == "4")
            \\
            \\  -- context = true starts at the summary.
            \\  local view, vn = jig.history({ context = true })
            \\  assert(vn == 5 and #view == 5 and view[1].id == "5" and view[1].kind == "summary")
            \\
            \\  -- Missing / empty agent returns nil, err.
            \\  local m, merr = jig.history({ agent = "missing" })
            \\  assert(m == nil and merr == "unknown agent missing")
            \\  local e, eerr = jig.history({ agent = "" })
            \\  assert(e == nil and eerr == "unknown agent")
            \\
            \\  -- Invalid options raise clear errors.
            \\  assert(not pcall(jig.history, "bad"))
            \\  assert(not pcall(jig.history, { kind = "bogus" }))
            \\  assert(not pcall(jig.history, { at = 1 }))
            \\  assert(not pcall(jig.history, { limit = 0 }))
            \\  assert(not pcall(jig.history, { limit = -1 }))
            \\  assert(not pcall(jig.history, { limit = 1.5 }))
            \\  assert(not pcall(jig.history, { limit = true }))
            \\  assert(not pcall(jig.history, { since = 0/0 }))
            \\  assert(not pcall(jig.history, { ["until"] = math.huge }))
            \\  assert(not pcall(jig.history, { include_children = true, at = "4" }))
            \\  assert(not pcall(jig.history, { include_children = true, context = true }))
            \\  assert(not pcall(jig.history, { include_children = true, from = "1" }))
            \\  assert(not pcall(jig.history, { include_children = true, to = "2" }))
            \\  return "ok"
            \\end }
        );

        t.made = t.builder.registry();
        const ui: registry.Ui = .{ .name = "tui", .options_json = "{}" };
        _ = t.made.uiAttach(t.dir.arena(), ui, null);
        try t.host.vm.run("assert(#outside == 8)", "=test");

        t.dir.metadata = .{ .session = "s1", .agent = &agents.default, .agent_id = "s1", .cwd = "/work" };
        const result = t.call("check", "{}");
        try testing.expect(!result.is_error);
        try testing.expectEqualStrings("ok", result.text);
        try testing.expect(!source.last_script_visible);
    }
}

test "ctx.history exposes posted entries with name, text and decoded data" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();

        const Source = struct {
            entries: []const Journal.Snapshot,

            const Self = @This();

            fn read(
                ctx: *anyopaque,
                arena: Allocator,
                agent: ?[]const u8,
                query: Journal.HistoryQuery,
            ) Host.CoreHooks.HistoryError!?Journal.HistoryPage {
                const self: *const Self = @ptrCast(@alignCast(ctx));
                if (agent) |target| if (!std.mem.eql(u8, target, "s1")) return null;
                const copy = try arena.dupe(Journal.Snapshot, self.entries);
                return try Journal.filterAndSliceSnapshots(arena, copy, query);
            }
        };
        const entries = [_]Journal.Snapshot{
            .{ .id = 1, .body = .{ .post = .{
                .name = "test.sample",
                .data = "{\"n\":1}",
                .origin = .agent,
                .from = "s1/1",
            } } },
            .{ .id = 2, .body = .{ .post = .{
                .name = "watch.changed",
                .text = "changed",
                .visibility = .agent,
            } } },
            .{ .id = 3, .body = .{ .post = .{ .text = "note", .visibility = .user, .origin = .client } } },
        };
        var source: Source = .{ .entries = &entries };
        t.host.core = .{ .ctx = &source, .read_history = Source.read };

        try t.loadClean(
            \\jig.tool { name = "check", advance = function(ctx)
            \\  local all, n = jig.history()
            \\  assert(n == 3 and #all == 3)
            \\  assert(all[1].kind == "post" and all[1].name == "test.sample")
            \\  assert(all[1].data.n == 1 and all[1].text == nil and all[1].from == nil)
            \\  assert(all[1].origin == "agent" and all[1].from_agent == "s1/1")
            \\  assert(all[1].visibility == nil)
            \\  assert(all[2].kind == "post" and all[2].name == "watch.changed" and all[2].text == "changed")
            \\  assert(all[2].visibility == "agent")
            \\  assert(all[2].origin == "extension" and all[2].from_agent == nil)
            \\  assert(all[3].kind == "post" and all[3].text == "note" and all[3].name == nil and all[3].data == nil)
            \\  assert(all[3].visibility == "user" and all[3].origin == "client")
            \\  local named, nn = jig.history({ name = "test.sample" })
            \\  assert(nn == 1 and #named == 1 and named[1].id == "1")
            \\  local posts, pn = jig.history({ kind = "post", from = 2 })
            \\  assert(pn == 3 and #posts == 2 and posts[1].id == "2" and posts[2].id == "3")
            \\  return "ok"
            \\end }
        );

        t.made = t.builder.registry();
        t.dir.metadata = .{ .session = "s1", .agent = &agents.default, .agent_id = "s1", .cwd = "/work" };
        const result = t.call("check", "{}");
        try testing.expect(!result.is_error);
        try testing.expectEqualStrings("ok", result.text);
    }
}

test "ctx.history frees snapshot scratch before returning" {
    var t: TestHost = undefined;
    try t.init(testing.io, .{});
    defer t.deinit();

    const Source = struct {
        const Self = @This();
        host: *Host,
        peak_job_scratch: usize = 0,

        fn read(
            ctx: *anyopaque,
            arena: Allocator,
            _: ?[]const u8,
            query: Journal.HistoryQuery,
        ) Host.CoreHooks.HistoryError!?Journal.HistoryPage {
            const self: *Self = @ptrCast(@alignCast(ctx));
            const payload = try arena.alloc(u8, 64 * 1024);
            @memset(payload, 'x');
            const out = try arena.alloc(Journal.Snapshot, 1);
            out[0] = .{ .id = 1, .body = .{ .user = .{ .text = payload } } };
            if (self.host.job()) |work| {
                self.peak_job_scratch = @max(self.peak_job_scratch, work.scratch.queryCapacity());
            }
            return try Journal.filterAndSliceSnapshots(arena, out, query);
        }
    };
    var source: Source = .{ .host = t.host };
    t.host.core = .{ .ctx = &source, .read_history = Source.read };

    try t.loadClean(
        \\jig.tool { name = "repeat", advance = function(ctx)
        \\  for _ = 1, 8 do
        \\    local items, n = jig.history()
        \\    assert(n == 1 and #items == 1 and #items[1].text == 65536)
        \\  end
        \\  return "ok"
        \\end }
    );

    t.made = t.builder.registry();
    t.dir.metadata = .{ .session = "s1", .agent = &agents.default, .agent_id = "s1", .cwd = "/work" };
    const result = t.call("repeat", "{}");
    try testing.expect(!result.is_error);
    try testing.expectEqualStrings("ok", result.text);
    try testing.expect(source.peak_job_scratch < 64 * 1024);
}

test "jig.history frees its page when an entry cannot become a Lua value" {
    var t: TestHost = undefined;
    try t.init(testing.io, .{});
    defer t.deinit();

    const Source = struct {
        fn read(
            _: *anyopaque,
            arena: Allocator,
            _: ?[]const u8,
            query: Journal.HistoryQuery,
        ) Host.CoreHooks.HistoryError!?Journal.HistoryPage {
            const open: [100]u8 = @splat('[');
            const shut: [100]u8 = @splat(']');
            const calls = try arena.dupe(provider.ToolCall, &.{
                .{ .id = "c1", .name = "read", .args_json = try arena.dupe(u8, &open ++ &shut) },
            });
            const out = try arena.alloc(Journal.Snapshot, 1);
            out[0] = .{ .id = 1, .body = .{ .assistant = .{ .text = "", .thinking = "", .calls = calls } } };
            return try Journal.filterAndSliceSnapshots(arena, out, query);
        }
    };
    var unused: u8 = 0;
    t.host.core = .{ .ctx = &unused, .read_history = Source.read };

    try t.loadClean(
        \\jig.tool { name = "deep", advance = function()
        \\  local ok, message = pcall(jig.history)
        \\  assert(not ok and message:find("nested too deep", 1, true), message)
        \\  return "ok"
        \\end }
    );

    t.made = t.builder.registry();
    t.dir.metadata = .{ .session = "s1", .agent = &agents.default, .agent_id = "s1", .cwd = "/work" };
    const result = t.call("deep", "{}");
    try testing.expectEqualStrings("ok", result.text);
}

test "jig.history include_children uses default limit 100, yields, and reports cancellation" {
    var t: TestHost = undefined;
    try t.init(testing.io, .{});
    defer t.deinit();

    const Source = struct {
        const Self = @This();
        calls: usize = 0,
        last_limit: ?usize = null,
        cancel_next: bool = false,
        deep_json: bool = false,

        fn readSubtree(
            ctx: *anyopaque,
            arena: Allocator,
            _: ?[]const u8,
            query: Journal.HistoryQuery,
            _: ?*const Latch,
            _: ?*const Latch,
        ) Host.CoreHooks.HistoryError!?Journal.HistoryPage {
            const self: *Self = @ptrCast(@alignCast(ctx));
            self.calls += 1;
            self.last_limit = query.limit;
            if (self.cancel_next) return error.Canceled;
            const entries = try arena.alloc(Journal.Snapshot, 1);
            if (self.deep_json) {
                const depth = 80;
                const json = try arena.alloc(u8, depth * 2);
                @memset(json[0..depth], '[');
                @memset(json[depth..], ']');
                entries[0] = .{
                    .id = 1,
                    .agent = "s1/2",
                    .time = 2500,
                    .body = .{ .tool_call = .{
                        .call_id = "c1",
                        .parent_call_id = "p1",
                        .name = "read",
                        .args_json = json,
                    } },
                };
                return .{ .entries = entries, .total = 1 };
            }
            entries[0] = .{ .id = 1, .agent = "s1/2", .time = 2500, .body = .{ .user = .{ .text = "child" } } };
            return .{ .entries = entries, .total = 1 };
        }
    };
    var source: Source = .{};
    t.host.core = .{ .ctx = &source, .read_subtree_history = Source.readSubtree };

    try t.loadClean(
        \\jig.tool { name = "scan", advance = function()
        \\  local items, n = jig.history({ include_children = true })
        \\  assert(n == 1 and #items == 1 and items[1].agent == "s1/2" and items[1].time == 2.5)
        \\  local co = coroutine.create(function()
        \\    local inner, inn = jig.history({ include_children = true, limit = false })
        \\    assert(inn == 1 and #inner == 1)
        \\    return true
        \\  end)
        \\  local ok, res = coroutine.resume(co)
        \\  assert(ok and res == true)
        \\  return "ok"
        \\end }
    );
    t.made = t.builder.registry();
    t.dir.metadata = .{ .session = "s1", .agent = &agents.default, .agent_id = "s1", .cwd = "/work" };
    const result = t.call("scan", "{}");
    try testing.expect(!result.is_error);
    try testing.expectEqualStrings("ok", result.text);
    try testing.expectEqual(@as(usize, 2), source.calls);
    try testing.expectEqual(@as(?usize, null), source.last_limit);

    source.cancel_next = true;
    const canceled = t.call("scan", "{}");
    try testing.expect(canceled.is_error);
    try testing.expect(std.mem.find(u8, canceled.text, "canceled") != null);

    source.cancel_next = false;
    source.deep_json = true;
    const deep_err = t.call("scan", "{}");
    try testing.expect(deep_err.is_error);
}

test "ctx.history sees the prompt or task in turn_start, pre-compaction entries, and child agent's own history" {
    var t: TestHost = undefined;
    try t.init(testing.io, .{});
    defer t.deinit();

    try t.loadClean(
        \\seen = { starts = {}, sub = {} }
        \\jig.on("turn_start", function(ctx)
        \\  local kind = ctx.agent.parent and "post" or "user"
        \\  local last, n = jig.history({ agent = ctx.agent.id, kind = kind, from = -1 })
        \\  if ctx.agent.parent then
        \\    table.insert(seen.sub, { count = n, text = last[1] and last[1].text, id = last[1] and last[1].id })
        \\  else
        \\    table.insert(seen.starts, { count = n, text = last[1] and last[1].text, id = last[1] and last[1].id })
        \\  end
        \\end)
        \\jig.on("turn_end", function(ctx)
        \\  if ctx.agent.parent then return end
        \\  local all, n = jig.history({ agent = ctx.agent.id })
        \\  seen.last_all = { count = n, first_text = all[1] and all[1].text, first_id = all[1] and all[1].id }
        \\  local view, vn = jig.history({ agent = ctx.agent.id, context = true })
        \\  seen.last_view = { count = vn, first_kind = view[1] and view[1].kind }
        \\  if seen.starts[1] and seen.starts[1].id then
        \\    local since, sn = jig.history({ agent = ctx.agent.id, from = seen.starts[1].id })
        \\    seen.since_first = { count = sn, len = #since, first_id = since[1] and since[1].id }
        \\    local at_first, an = jig.history({ agent = ctx.agent.id, at = seen.starts[1].id })
        \\    seen.at_first = { count = an, len = #at_first, text = at_first[1] and at_first[1].text }
        \\  end
        \\end)
    );
    var kinds: tools.agent.Agents = .{ .definitions = &.{agents.default} };
    try t.builder.register(tools.agent.spawn_tool);
    const made = t.builder.registry();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const journal = try testing.allocator.create(Journal);
    const sid = "20260102T030405-0123abcd";
    try journal.create(testing.io, tmp.dir, sid, "/work");

    var script: provider_testing.Scripted = .init(testing.io, &.{
        .{
            .calls = &.{
                provider_testing.toolCall("call-sub", "agent__spawn", "{\"title\":\"help\",\"prompt\":\"sub task\"}"),
            },
            .finish = .tool_calls,
            .prompt = "first prompt",
        },
        .{ .text = &.{"waiting"}, .prompt = "first prompt" },
        .{ .text = &.{"sub reply"}, .hold = true, .prompt = "sub task" },
        .{ .text = &.{"root reply"}, .prompt = "first prompt" },
        .{ .text = &.{"compacted summary"} },
        .{ .text = &.{"after compact"} },
    });
    defer script.deinit();
    var log: protocol_testing.EventLog(protocol.Message) = .{ .io = testing.io, .skip = protocol_testing.isState };
    defer log.deinit();
    const model: models.Entry = .{
        .name = "model",
        .id = "provider/model",
        .provider = "fake",
        .context_window = 1000,
        .max_output = 0,
    };
    const core = try Core.init(testing.allocator, testing.io, .{
        .environ = .empty,
        .providers = &.{.{ .name = "fake", .provider = script.asProvider() }},
        .base_prompt = "system",
        .registry = &made,
        .models = (&model)[0..1],
        .model = 0,
        .cwd = "/work",
        .session_id = sid,
        .journal = journal,
        .agents = &kinds,
        .compaction = .{ .auto = false, .reserve = 200, .keep_recent = 1 },
    });
    defer core.deinit();

    t.host.sink = core.notifier();
    t.host.core = .from(core);
    try core.start();
    const link = try core.connect(log.deliveries(), null);
    defer link.close();

    try testing.expect(link.requests().send(.{ .id = 0, .method = .{ .attach = .{ .version = protocol.version } } }));
    try testing.expect(
        link.requests().send(.{ .id = 1, .method = .{ .subscribe = .{
            .agent = try testing.allocator.dupe(u8, sid),
        } } }),
    );
    try testing.expect(link.requests().send(.{
        .id = 2,
        .method = .{ .prompt_send = .{
            .agent = try testing.allocator.dupe(u8, sid),
            .text = try testing.allocator.dupe(u8, "first prompt"),
        } },
    }));
    // Hold the child agent reply until run 1 finishes so run 2 always runs deterministically.
    try log.waitForRunEnds(1);
    script.release();
    try log.waitForRunEnds(2);

    try testing.expect(link.requests().send(.{
        .id = 3,
        .method = .{ .action_run = .{
            .agent = try testing.allocator.dupe(u8, sid),
            .name = try testing.allocator.dupe(u8, "compact"),
        } },
    }));
    try log.waitForRunEnds(3);

    try testing.expect(link.requests().send(.{
        .id = 4,
        .method = .{ .prompt_send = .{
            .agent = try testing.allocator.dupe(u8, sid),
            .text = try testing.allocator.dupe(u8, "second prompt"),
        } },
    }));
    try log.waitForRunEnds(4);

    try t.host.vm.run(
        \\assert(seen.starts[1] and seen.starts[1].count == 1 and seen.starts[1].text == "first prompt")
        \\assert(#seen.sub == 1 and seen.sub[1].count == 1)
        \\assert(seen.sub[1].text:find("sub task", 1, true) and not seen.sub[1].text:find("first prompt", 1, true))
        \\assert(seen.last_all.first_text == "first prompt" and seen.last_all.first_id == seen.starts[1].id)
        \\assert(seen.last_view.first_kind == "summary")
        \\assert(seen.since_first.first_id == seen.starts[1].id and seen.since_first.len == seen.last_all.count)
        \\assert(seen.at_first.count == 1 and seen.at_first.len == 1 and seen.at_first.text == "first prompt")
    , "=test");
}

test "step_start event.messages appends messages to one request without entering history or UI" {
    var t: TestHost = undefined;
    try t.init(testing.io, .{});
    defer t.deinit();

    try t.loadClean(
        \\calls = 0
        \\saw_from_first = nil
        \\posts_in_history = nil
        \\jig.tool { name = "ping", advance = function() return "pong" end }
        \\jig.on("step_start", function(_, event)
        \\  calls = calls + 1
        \\  if calls == 1 then
        \\    table.insert(event.messages, "first note")
        \\    table.insert(event.messages, { name = "test.nudge", text = "second note" })
        \\  end
        \\end)
        \\jig.on("step_start", function(_, event)
        \\  if calls == 1 then
        \\    local first, second = event.messages[1], event.messages[2]
        \\    saw_from_first = #event.messages .. ":" .. tostring(first.name) .. ":" .. first.text .. ":" .. second.name
        \\    table.insert(event.messages, { text = "third note" })
        \\  end
        \\end)
        \\jig.on("step_start", function(_, event)
        \\  if calls == 1 then
        \\    event.messages = { 123 }
        \\  end
        \\end)
        \\jig.on("step_start", function(_, event)
        \\  if calls == 1 then
        \\    event.messages = { { name = "jig.note", text = "reserved" } }
        \\  end
        \\end)
        \\jig.on("turn_end", function(ctx)
        \\  local _, n = jig.history({ agent = ctx.agent.id, kind = "post" })
        \\  posts_in_history = n
        \\end)
    );
    const made = t.builder.registry();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const journal = try testing.allocator.create(Journal);
    const sid = "20260102T030405-0123abcd";
    try journal.create(testing.io, tmp.dir, sid, "/work");

    var script: provider_testing.Scripted = .init(testing.io, &.{
        .{ .calls = &.{provider_testing.toolCall("call-1", "ping", "{}")}, .finish = .tool_calls },
        .{ .text = &.{"done"} },
    });
    defer script.deinit();
    var log: protocol_testing.EventLog(protocol.Message) = .{ .io = testing.io, .skip = protocol_testing.isState };
    defer log.deinit();
    const model: models.Entry = .{ .name = "model", .id = "provider/model", .provider = "fake", .max_output = 0 };
    const core = try Core.init(testing.allocator, testing.io, .{
        .environ = .empty,
        .providers = &.{.{ .name = "fake", .provider = script.asProvider() }},
        .base_prompt = "system",
        .registry = &made,
        .models = (&model)[0..1],
        .model = 0,
        .cwd = "/work",
        .session_id = sid,
        .journal = journal,
    });
    defer core.deinit();
    t.host.sink = core.notifier();
    t.host.core = .from(core);
    try core.start();
    const link = try core.connect(log.deliveries(), null);
    defer link.close();

    try testing.expect(link.requests().send(.{ .id = 0, .method = .{ .attach = .{ .version = protocol.version } } }));
    try testing.expect(
        link.requests().send(.{ .id = 1, .method = .{ .subscribe = .{
            .agent = try testing.allocator.dupe(u8, sid),
        } } }),
    );
    try testing.expect(link.requests().send(.{
        .id = 2,
        .method = .{ .prompt_send = .{
            .agent = try testing.allocator.dupe(u8, sid),
            .text = try testing.allocator.dupe(u8, "go"),
        } },
    }));
    try log.waitForRunEnds(1);

    const first = script.requests.items[0].messages;
    try testing.expectEqual(4, first.len);
    try testing.expectEqualStrings("go", first[0].user.text);
    try testing.expectEqualDeep(provider.Posted{ .text = "first note" }, first[1].post);
    try testing.expectEqualDeep(provider.Posted{ .name = "test.nudge", .text = "second note" }, first[2].post);
    try testing.expectEqualDeep(provider.Posted{ .text = "third note" }, first[3].post);

    const second = script.requests.items[1].messages;
    try testing.expectEqual(3, second.len);
    try testing.expectEqualStrings("pong", second[2].tool_result.text);

    for (log.events.items) |msg| try testing.expect(msg != .post and msg != .user_message or
        std.mem.eql(u8, msg.user_message.text orelse "", "go"));
    const snap = try journal.snapshot(t.dir.arena());
    try testing.expect(std.mem.find(u8, snap, "note") == null);
    try t.host.vm.run(
        \\assert(saw_from_first == "2:nil:first note:test.nudge", tostring(saw_from_first))
        \\assert(posts_in_history == 0, tostring(posts_in_history))
    , "=test");
}

test "examples/tools/question.lua asks the user and returns the answers" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        var fake: FakeDialoger = .{ .io = io };
        defer fake.deinit();
        t.host.core = fake.coreHooks();
        t.dir.metadata.agent_id = "s/3";
        try t.host.setModuleDirs(&.{"examples"});
        try t.loadClean("require('tools.question')");

        const Check = struct {
            fn run(host: *TestHost, out: *tools.Result) void {
                out.* = host.call("question",
                    \\{"questions": [
                    \\  {"question": "Which color?", "header": "Color",
                    \\   "options": [{"label": "red"}, {"label": "blue", "description": "calm"}]},
                    \\  {"question": "Which sizes?", "header": "Size", "multiple": true,
                    \\   "options": [{"label": "S"}, {"label": "M"}]}
                    \\]}
                );
            }
        };
        var answer: tools.Result = .{ .text = "unset", .is_error = false };
        var waiting = try io.concurrent(Check.run, .{ &t, &answer });
        for (0..2000) |_| {
            if (fake.openedCount() == 1) break;
            try Io.sleep(io, .fromMilliseconds(1), .awake);
        }
        const asked = fake.last();
        const asker = asked.agent;
        try testing.expectEqual(2, asked.questions.len);
        try testing.expectEqualStrings("Size", asked.questions[1].header);
        try testing.expect(asked.questions[1].multiple);
        try testing.expectEqualStrings("calm", asked.questions[0].options[1].detail);
        try testing.expectEqualStrings("Other", asked.questions[0].options[2].label);
        try testing.expect(asked.questions[0].options[2].input != null);

        deliver(&t, .{ .id = 1, .answer = .{ .chosen = &.{
            &.{.{ .index = 2, .text = "green" }},
            &.{ .{ .index = 0 }, .{ .index = 1 } },
        } } });
        waiting.await(io);
        try testing.expectEqualStrings("s/3", asker);
        try testing.expect(!answer.is_error);
        try testing.expectEqualStrings("Which color?: green\nWhich sizes?: S, M", answer.text);

        waiting = try io.concurrent(Check.run, .{ &t, &answer });
        for (0..2000) |_| {
            if (fake.openedCount() == 2) break;
            try Io.sleep(io, .fromMilliseconds(1), .awake);
        }
        deliver(&t, .{ .id = 2, .answer = .cancel });
        waiting.await(io);
        try testing.expect(answer.is_error);
    }
}

test "examples/hooks/progress.lua nudges once per quiet stretch, respects time, text reset, child agents, and toggle" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        const hasProgress = struct {
            fn check(messages: []const provider.Message) bool {
                for (messages) |msg| switch (msg) {
                    .post => |posted| if (std.mem.eql(u8, posted.name, "progress.nudge")) return true,
                    else => {},
                };
                return false;
            }
        }.check;

        {
            var t: TestHost = undefined;
            try t.init(io, .{});
            defer t.deinit();
            try t.host.setModuleDirs(&.{"examples"});
            try t.loadClean(
                \\local progress = require("hooks.progress")
                \\progress.calls = 2
                \\progress.minutes = false
                \\jig.tool { name = "step", advance = function() return "ok" end }
            );
            const made = t.builder.registry();
            var script: provider_testing.Scripted = .init(io, &.{
                .{
                    .thinking = &.{"hmm"},
                    .calls = &.{provider_testing.toolCall("c1", "step", "{}")},
                    .finish = .tool_calls,
                },
                .{ .calls = &.{provider_testing.toolCall("c2", "step", "{}")}, .finish = .tool_calls },
                .{ .calls = &.{provider_testing.toolCall("c3", "step", "{}")}, .finish = .tool_calls },
                .{
                    .text = &.{"halfway"},
                    .calls = &.{provider_testing.toolCall("c4", "step", "{}")},
                    .finish = .tool_calls,
                },
                .{ .calls = &.{provider_testing.toolCall("c5", "step", "{}")}, .finish = .tool_calls },
                .{ .text = &.{"done"} },
            });
            defer script.deinit();
            var log: protocol_testing.EventLog(protocol.Message) = .{ .io = io, .skip = protocol_testing.isState };
            defer log.deinit();
            const model: models.Entry = .{
                .name = "model",
                .id = "provider/model",
                .provider = "fake",
                .max_output = 0,
            };
            const sid = "20260102T030405-0123abcd";
            const core = try Core.init(testing.allocator, io, .{
                .environ = .empty,
                .providers = &.{.{ .name = "fake", .provider = script.asProvider() }},
                .base_prompt = "system",
                .registry = &made,
                .models = (&model)[0..1],
                .model = 0,
                .cwd = "/work",
                .session_id = sid,
            });
            defer core.deinit();
            t.host.sink = core.notifier();
            t.host.core = .from(core);
            try core.start();
            const link = try core.connect(log.deliveries(), null);
            defer link.close();
            try testing.expect(link.requests().send(.{ .id = 0, .method = .{ .attach = .{
                .version = protocol.version,
            } } }));
            try testing.expect(
                link.requests().send(.{ .id = 1, .method = .{ .subscribe = .{
                    .agent = try testing.allocator.dupe(u8, sid),
                } } }),
            );
            try testing.expect(link.requests().send(.{
                .id = 2,
                .method = .{ .prompt_send = .{
                    .agent = try testing.allocator.dupe(u8, sid),
                    .text = try testing.allocator.dupe(u8, "go"),
                } },
            }));
            try log.waitForRunEnds(1);

            try testing.expectEqual(6, script.requests.items.len);
            try testing.expect(!hasProgress(script.requests.items[0].messages));
            try testing.expect(!hasProgress(script.requests.items[1].messages));
            try testing.expect(hasProgress(script.requests.items[2].messages));
            try testing.expect(!hasProgress(script.requests.items[3].messages));
            try testing.expect(!hasProgress(script.requests.items[4].messages));
            try testing.expect(hasProgress(script.requests.items[5].messages));
            const req3 = script.requests.items[2].messages;
            try testing.expectEqualStrings("ok", req3[req3.len - 2].tool_result.text);
            for (log.events.items) |msg| try testing.expect(msg != .post);
        }

        {
            var clock: std.atomic.Value(i64) = .init(1_000_250);
            const WaitTool = struct {
                fn run(base: *const tools.Tool, _: tools.Context, _: Allocator, _: []const u8) tools.Result {
                    const ptr: *std.atomic.Value(i64) = @ptrCast(@alignCast(base.ctx.?));
                    _ = ptr.fetchAdd(200_500, .monotonic);
                    return .{ .text = "waited" };
                }
            };
            var t: TestHost = undefined;
            try t.init(io, .{});
            defer t.deinit();
            t.host.now_ms = &clock;
            try t.host.setModuleDirs(&.{"examples"});
            try t.builder.register(.{
                .name = "wait_step",
                .description = "advances the clock",
                .parameters_json = "{}",
                .ctx = &clock,
                .execute = WaitTool.run,
            });
            try t.loadClean(
                \\progress = require("hooks.progress")
                \\progress.calls = 99
                \\progress.minutes = 3
            );
            const made = t.builder.registry();
            var script: provider_testing.Scripted = .init(io, &.{
                .{ .calls = &.{provider_testing.toolCall("t1", "wait_step", "{}")}, .finish = .tool_calls },
                .{ .text = &.{"done 1"} },
                .{ .calls = &.{provider_testing.toolCall("t2", "wait_step", "{}")}, .finish = .tool_calls },
                .{ .text = &.{"done 2"} },
            });
            defer script.deinit();
            var log: protocol_testing.EventLog(protocol.Message) = .{ .io = io, .skip = protocol_testing.isState };
            defer log.deinit();
            const model: models.Entry = .{
                .name = "model",
                .id = "provider/model",
                .provider = "fake",
                .max_output = 0,
            };
            const sid = "20260102T030405-0123abce";
            const core = try Core.init(testing.allocator, io, .{
                .environ = .empty,
                .providers = &.{.{ .name = "fake", .provider = script.asProvider() }},
                .base_prompt = "system",
                .registry = &made,
                .models = (&model)[0..1],
                .model = 0,
                .cwd = "/work",
                .session_id = sid,
            });
            defer core.deinit();
            t.host.sink = core.notifier();
            t.host.core = .from(core);
            try core.start();
            const link = try core.connect(log.deliveries(), null);
            defer link.close();
            try testing.expect(link.requests().send(.{ .id = 0, .method = .{ .attach = .{
                .version = protocol.version,
            } } }));
            try testing.expect(
                link.requests().send(.{ .id = 1, .method = .{ .subscribe = .{
                    .agent = try testing.allocator.dupe(u8, sid),
                } } }),
            );
            try testing.expect(link.requests().send(.{
                .id = 2,
                .method = .{ .prompt_send = .{
                    .agent = try testing.allocator.dupe(u8, sid),
                    .text = try testing.allocator.dupe(u8, "first"),
                } },
            }));
            try log.waitForRunEnds(1);

            try t.host.vm.run("progress.enabled = false", "=test");
            try testing.expect(link.requests().send(.{
                .id = 3,
                .method = .{ .prompt_send = .{
                    .agent = try testing.allocator.dupe(u8, sid),
                    .text = try testing.allocator.dupe(u8, "second"),
                } },
            }));
            try log.waitForRunEnds(2);

            try testing.expectEqual(4, script.requests.items.len);
            try testing.expect(!hasProgress(script.requests.items[0].messages));
            try testing.expect(hasProgress(script.requests.items[1].messages));
            try testing.expect(!hasProgress(script.requests.items[2].messages));
            try testing.expect(!hasProgress(script.requests.items[3].messages));
        }

        for ([_]bool{ false, true }) |allow_sub| {
            var t: TestHost = undefined;
            try t.init(io, .{});
            defer t.deinit();
            try t.host.setModuleDirs(&.{"examples"});
            try t.loadClean(
                \\progress = require("hooks.progress")
                \\progress.calls = 1
                \\progress.minutes = false
                \\jig.tool { name = "step", advance = function() return "ok" end }
            );
            if (allow_sub) try t.host.vm.run("progress.children = true", "=test");
            var kinds: tools.agent.Agents = .{ .definitions = &.{agents.default} };
            try t.builder.register(tools.agent.spawn_tool);
            const made = t.builder.registry();
            var script: provider_testing.Scripted = .init(io, &.{
                .{
                    .calls = &.{
                        provider_testing.toolCall("a1", "agent__spawn", "{\"title\":\"sub\",\"prompt\":\"sub work\"}"),
                    },
                    .finish = .tool_calls,
                    .prompt = "root prompt",
                },
                .{ .text = &.{"waiting"}, .prompt = "root prompt" },
                .{
                    .calls = &.{provider_testing.toolCall("s1", "step", "{}")},
                    .finish = .tool_calls,
                    .hold = true,
                    .prompt = "sub work",
                },
                .{ .text = &.{"sub done"}, .prompt = "sub work" },
                .{ .text = &.{"root done"}, .prompt = "root prompt" },
            });
            defer script.deinit();
            var log: protocol_testing.EventLog(protocol.Message) = .{ .io = io, .skip = protocol_testing.isState };
            defer log.deinit();
            const model: models.Entry = .{
                .name = "model",
                .id = "provider/model",
                .provider = "fake",
                .max_output = 0,
            };
            const sid = "20260102T030405-0123abcf";
            const core = try Core.init(testing.allocator, io, .{
                .environ = .empty,
                .providers = &.{.{ .name = "fake", .provider = script.asProvider() }},
                .base_prompt = "system",
                .registry = &made,
                .models = (&model)[0..1],
                .model = 0,
                .cwd = "/work",
                .session_id = sid,
                .agents = &kinds,
            });
            defer core.deinit();
            t.host.sink = core.notifier();
            t.host.core = .from(core);
            try core.start();
            const link = try core.connect(log.deliveries(), null);
            defer link.close();
            try testing.expect(link.requests().send(.{ .id = 0, .method = .{ .attach = .{
                .version = protocol.version,
            } } }));
            try testing.expect(
                link.requests().send(.{ .id = 1, .method = .{ .subscribe = .{
                    .agent = try testing.allocator.dupe(u8, sid),
                } } }),
            );
            try testing.expect(link.requests().send(.{
                .id = 2,
                .method = .{ .prompt_send = .{
                    .agent = try testing.allocator.dupe(u8, sid),
                    .text = try testing.allocator.dupe(u8, "root prompt"),
                } },
            }));
            try log.waitForRunEnds(1);
            script.release();
            try log.waitForRunEnds(2);

            var sub_second: ?[]const provider.Message = null;
            for (script.requests.items) |req| {
                if (req.messages.len >= 3 and req.messages[0] == .post and
                    std.mem.find(u8, req.messages[0].post.text, "sub work") != null)
                {
                    sub_second = req.messages;
                }
            }
            try testing.expect(sub_second != null);
            try testing.expectEqual(allow_sub, hasProgress(sub_second.?));
        }
    }
}

test "examples/hooks/changed-files.lua notes files that changed since the model read them" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        const note = struct {
            fn of(messages: []const provider.Message) ?[]const u8 {
                var found: ?[]const u8 = null;
                for (messages) |msg| switch (msg) {
                    .post => |posted| if (std.mem.eql(u8, posted.name, "changed_files.note")) {
                        found = posted.text;
                    },
                    else => {},
                };
                return found;
            }
        }.of;

        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        try t.host.setModuleDirs(&.{"examples"});
        try t.loadClean(
            \\require("hooks.changed-files")
            \\jig.tool {
            \\  name = "change",
            \\  advance = function(ctx, args)
            \\    for _, path in ipairs(args.paths) do
            \\      if args.remove then ctx.fs.remove(path) else ctx.fs.write(path, "changed text\n") end
            \\    end
            \\    return "ok"
            \\  end,
            \\}
        );
        _ = try t.dir.write("a.txt", "a\n");
        _ = try t.dir.write("b.txt", "b\n");
        _ = try t.dir.write("sub/c.txt", "c\n");
        const made = t.builder.registry();
        var script: provider_testing.Scripted = .init(io, &.{
            .{ .calls = &.{
                provider_testing.toolCall("r1", "read", "{\"path\":\"sub/c.txt\"}"),
                provider_testing.toolCall("r2", "read", "{\"path\":\"b.txt\"}"),
                provider_testing.toolCall("r3", "read", "{\"path\":\"a.txt\"}"),
            }, .finish = .tool_calls },
            .{ .calls = &.{
                provider_testing.toolCall("c1", "change", "{\"paths\":[\"sub/c.txt\",\"a.txt\"]}"),
            }, .finish = .tool_calls },
            .{ .calls = &.{
                provider_testing.toolCall(
                    "e1",
                    "edit",
                    "{\"path\":\"b.txt\",\"edits\":[{\"old\":\"b\",\"new\":\"bigger b\"}]}",
                ),
                provider_testing.toolCall("w1", "write", "{\"path\":\"d.txt\",\"content\":\"d\\n\"}"),
            }, .finish = .tool_calls },
            .{ .calls = &.{
                provider_testing.toolCall("c2", "change", "{\"paths\":[\"a.txt\"]}"),
            }, .finish = .tool_calls },
            .{ .calls = &.{
                provider_testing.toolCall("c3", "change", "{\"paths\":[\"d.txt\"],\"remove\":true}"),
            }, .finish = .tool_calls },
            .{ .text = &.{"done"} },
        });
        defer script.deinit();
        var log: protocol_testing.EventLog(protocol.Message) = .{ .io = io, .skip = protocol_testing.isState };
        defer log.deinit();
        const model: models.Entry = .{
            .name = "model",
            .id = "provider/model",
            .provider = "fake",
            .max_output = 0,
        };
        const sid = "20260102T030405-0123abcf";
        const core = try Core.init(testing.allocator, io, .{
            .environ = .empty,
            .providers = &.{.{ .name = "fake", .provider = script.asProvider() }},
            .base_prompt = "system",
            .registry = &made,
            .models = (&model)[0..1],
            .model = 0,
            .cwd = t.dir.root,
            .session_id = sid,
        });
        defer core.deinit();
        t.host.sink = core.notifier();
        t.host.core = .from(core);
        try core.start();
        const link = try core.connect(log.deliveries(), null);
        defer link.close();
        try testing.expect(link.requests().send(.{ .id = 0, .method = .{ .attach = .{
            .version = protocol.version,
        } } }));
        try testing.expect(link.requests().send(.{ .id = 1, .method = .{ .subscribe = .{
            .agent = try testing.allocator.dupe(u8, sid),
        } } }));
        try testing.expect(link.requests().send(.{
            .id = 2,
            .method = .{ .prompt_send = .{
                .agent = try testing.allocator.dupe(u8, sid),
                .text = try testing.allocator.dupe(u8, "go"),
            } },
        }));
        try log.waitForRunEnds(1);

        const requests = script.requests.items;
        try testing.expectEqual(6, requests.len);
        try testing.expectEqual(null, note(requests[0].messages));
        try testing.expectEqual(null, note(requests[1].messages));
        try testing.expectEqualStrings(
            "[2 files you read changed since you read them: a.txt, sub/c.txt. Read them again before you edit them.]",
            note(requests[2].messages) orelse "",
        );
        try testing.expectEqual(null, note(requests[3].messages));
        try testing.expectEqual(null, note(requests[4].messages));
        try testing.expectEqualStrings(
            "[1 file you read changed since you read it: d.txt. Read it again before you edit it.]",
            note(requests[5].messages) orelse "",
        );
    }
}

test "examples/hooks/auto-title.lua titles the first prompt and keeps a title set before or during it" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        const runCase = struct {
            fn run(
                fn_io: Io,
                initial_title: []const u8,
                title_step: provider_testing.Scripted.Step,
                prompts: []const []const u8,
                expected_title: []const u8,
                expected_title_requests: usize,
                rename: ?[]const u8,
            ) !void {
                var gate: Io.Event = .unset;
                var gated_step = title_step;
                if (rename != null) gated_step.gate = &gate;
                var t: TestHost = undefined;
                try t.init(fn_io, .{});
                defer t.deinit();
                try t.host.setModuleDirs(&.{"examples"});
                try t.loadClean(
                    \\local auto = require("hooks.auto-title")
                    \\auto.max_length = 24
                    \\auto.model = "titles/small"
                );
                const made = t.builder.registry();
                var script: provider_testing.Scripted = .init(fn_io, &.{
                    .{ .text = &.{"done 1"} },
                    .{ .text = &.{"done 2"} },
                });
                defer script.deinit();
                var titles: provider_testing.Scripted = .init(fn_io, &.{gated_step});
                defer titles.deinit();
                var log: protocol_testing.EventLog(protocol.Message) = .{
                    .io = fn_io,
                    .skip = protocol_testing.isState,
                };
                defer log.deinit();
                const entries: [2]models.Entry = .{
                    .{ .name = "model", .id = "provider/model", .provider = "fake", .max_output = 0 },
                    .{ .name = "small", .id = "provider/small", .provider = "titles", .max_output = 0 },
                };
                const sid = "20260102T030405-0123abdd";
                const core = try Core.init(testing.allocator, fn_io, .{
                    .environ = .empty,
                    .providers = &.{
                        .{ .name = "fake", .provider = script.asProvider() },
                        .{ .name = "titles", .provider = titles.asProvider() },
                    },
                    .base_prompt = "system",
                    .registry = &made,
                    .models = &entries,
                    .model = 0,
                    .cwd = "/work",
                    .session_id = sid,
                    .title = initial_title,
                });
                defer core.deinit();
                t.host.sink = core.notifier();
                t.host.core = .from(core);
                try core.start();
                const link = try core.connect(log.deliveries(), null);
                defer link.close();
                try testing.expect(link.requests().send(.{ .id = 0, .method = .{ .attach = .{
                    .version = protocol.version,
                } } }));
                try testing.expect(
                    link.requests().send(.{ .id = 1, .method = .{ .subscribe = .{
                        .agent = try testing.allocator.dupe(u8, sid),
                    } } }),
                );
                for (prompts, 0..) |prompt, idx| {
                    try testing.expect(link.requests().send(.{
                        .id = @intCast(idx + 2),
                        .method = .{ .prompt_send = .{
                            .agent = try testing.allocator.dupe(u8, sid),
                            .text = try testing.allocator.dupe(u8, prompt),
                        } },
                    }));
                    try log.waitForRunEnds(idx + 1);
                }
                if (rename) |title| {
                    try core.setTitle(sid, title);
                    gate.set(fn_io);
                }
                while (!t.host.backgroundIdle()) try fn_io.sleep(.fromMilliseconds(1), .awake);
                const actual = (try core.titleOf(sid, testing.allocator)).?;
                defer testing.allocator.free(actual);
                try testing.expectEqualStrings(expected_title, actual);
                try testing.expectEqual(prompts.len, script.count());
                try testing.expectEqual(expected_title_requests, titles.count());
            }
        }.run;

        try runCase(
            io,
            "",
            .{ .text = &.{"\"Fix session title persistence.\"\nextra line"} },
            &.{ "Fix session title persistence", "Follow up question" },
            "Fix session title persis",
            1,
            null,
        );
        try runCase(io, "User chosen title", .{}, &.{"Do something"}, "User chosen title", 0, null);
        try runCase(
            io,
            "",
            .{ .fail = error.Provider, .detail = "temporary outage" },
            &.{"Hello"},
            "",
            1,
            null,
        );
        try runCase(
            io,
            "",
            .{ .text = &.{"Generated title"} },
            &.{"Hello"},
            "Renamed",
            1,
            "Renamed",
        );
    }
}

test "ctx.interrupt parses agent and reason and rejects invalid options" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        const Capture = struct {
            called: bool = false,
            caller: ?[]const u8 = null,
            target: ?[]const u8 = null,
            reason: ?[]const u8 = null,
            arena: std.heap.ArenaAllocator,

            const Self = @This();

            fn interrupt(
                raw: *anyopaque,
                arena: Allocator,
                caller: ?[]const u8,
                target: []const u8,
                reason: ?[]const u8,
            ) tools.Result {
                const self: *Self = @ptrCast(@alignCast(raw));
                const a = self.arena.allocator();
                self.called = true;
                self.caller = if (caller) |id| a.dupe(u8, id) catch null else null;
                self.target = a.dupe(u8, target) catch null;
                self.reason = if (reason) |s| a.dupe(u8, s) catch null else null;
                return tools.plainResult(arena, "interrupted", false);
            }
        };

        var cap: Capture = .{ .arena = .init(testing.allocator) };
        defer cap.arena.deinit();

        var th: TestHost = undefined;
        try th.init(io, .{});
        defer th.deinit();
        th.host.core = .{ .ctx = &cap, .interrupt = Capture.interrupt };

        try th.loadClean(
            \\jig.tool({
            \\  name = "trigger",
            \\  description = "test ctx.interrupt",
            \\  parameters = { type = "object", properties = { mode = { type = "string" } } },
            \\  advance = function(ctx, args)
            \\    local mode = args.mode
            \\    if mode == "stop" then
            \\      assert(ctx.interrupt() == "interrupted")
            \\    elseif mode == "target" then
            \\      assert(ctx.interrupt({ agent = "s/5" }) == "interrupted")
            \\    elseif mode == "reason" then
            \\      assert(ctx.interrupt({ reason = "policy limit" }) == "interrupted")
            \\    elseif mode == "bad" then
            \\      assert(not pcall(ctx.interrupt, { reason = 123 }))
            \\      assert(not pcall(ctx.interrupt, { agent = "" }))
            \\      assert(not pcall(ctx.interrupt, { agent = 1 }))
            \\      assert(not pcall(ctx.interrupt, 42))
            \\    end
            \\    return "ok"
            \\  end,
            \\})
        );

        th.made = th.builder.registry();
        var ctx = th.dir.context();
        ctx.env.metadata.agent_id = "s/2";

        try testing.expect(!th.made.call(ctx, th.dir.arena(), "trigger", "{\"mode\":\"stop\"}").is_error);
        try testing.expectEqualStrings("s/2", cap.caller.?);
        try testing.expectEqualStrings("s/2", cap.target.?);
        try testing.expectEqual(@as(?[]const u8, null), cap.reason);

        try testing.expect(!th.made.call(ctx, th.dir.arena(), "trigger", "{\"mode\":\"target\"}").is_error);
        try testing.expectEqualStrings("s/5", cap.target.?);

        try testing.expect(!th.made.call(ctx, th.dir.arena(), "trigger", "{\"mode\":\"reason\"}").is_error);
        try testing.expectEqualStrings("policy limit", cap.reason.?);

        cap.called = false;
        try testing.expect(!th.made.call(ctx, th.dir.arena(), "trigger", "{\"mode\":\"bad\"}").is_error);
        try testing.expect(!cap.called);
    }
}

test "step_end and turn_end hooks run Lua loops and jig.exec after an interrupt" {
    var t: TestHost = undefined;
    try t.init(testing.io, .{});
    defer t.deinit();
    try t.loadClean(
        \\step_done = false
        \\turn_done = false
        \\jig.on("step_end", function()
        \\  for _ = 1, 20000 do end
        \\  local res = assert(jig.exec({ "/bin/sh", "-c", "printf step" }))
        \\  step_done = res.ok and res.stdout == "step"
        \\end)
        \\jig.on("turn_end", function()
        \\  for _ = 1, 20000 do end
        \\  local res = assert(jig.exec({ "/bin/sh", "-c", "printf run" }))
        \\  turn_done = res.ok and res.stdout == "run"
        \\end)
    );
    const made = t.builder.registry();

    var script: provider_testing.Scripted = .init(testing.io, &.{
        .{ .text = &.{"working"}, .wait_for_abort = true },
    });
    defer script.deinit();
    var log: protocol_testing.EventLog(protocol.Message) = .{ .io = testing.io, .skip = protocol_testing.isState };
    defer log.deinit();
    const model: models.Entry = .{ .name = "model", .id = "provider/model", .provider = "fake", .max_output = 0 };
    const sid = "20260102T030405-deadbeef";
    const core = try Core.init(testing.allocator, testing.io, .{
        .environ = .empty,
        .providers = &.{.{ .name = "fake", .provider = script.asProvider() }},
        .base_prompt = "system",
        .registry = &made,
        .models = (&model)[0..1],
        .model = 0,
        .cwd = t.dir.root,
        .session_id = sid,
    });
    defer core.deinit();
    t.host.sink = core.notifier();
    t.host.core = .from(core);
    try core.start();
    const link = try core.connect(log.deliveries(), null);
    defer link.close();

    try testing.expect(link.requests().send(.{ .id = 0, .method = .{ .attach = .{ .version = protocol.version } } }));
    try testing.expect(
        link.requests().send(.{ .id = 1, .method = .{ .subscribe = .{
            .agent = try testing.allocator.dupe(u8, sid),
        } } }),
    );
    try testing.expect(link.requests().send(.{
        .id = 2,
        .method = .{ .prompt_send = .{
            .agent = try testing.allocator.dupe(u8, sid),
            .text = try testing.allocator.dupe(u8, "stop me"),
        } },
    }));
    try log.waitFor(.text_delta, 1);
    try testing.expect(link.requests().send(.{
        .id = 3,
        .method = .{ .interrupt = try testing.allocator.dupe(u8, sid) },
    }));
    try log.waitForRunEnds(1);

    try t.host.vm.run("assert(step_done and turn_done)", "=test");
}

const TestNoticeWaiter = struct {
    const Data = struct {
        infos: usize = 0,
        errors: usize = 0,
        last_err: [128]u8 = undefined,
        last_err_len: usize = 0,
    };

    io: Io,
    state: Locked(Data) = .init(.{}),

    fn send(ctx: *anyopaque, level: tools.Notify.Level, text: []const u8) void {
        const self: *TestNoticeWaiter = @ptrCast(@alignCast(ctx));
        const guard = self.state.lock(self.io);
        defer guard.unlock(self.io);
        if (level == .err) {
            guard.value.errors += 1;
            const n = @min(text.len, guard.value.last_err.len);
            @memcpy(guard.value.last_err[0..n], text[0..n]);
            guard.value.last_err_len = n;
        } else {
            guard.value.infos += 1;
        }
        guard.broadcast(self.io);
    }

    fn waitInfos(self: *TestNoticeWaiter, target: usize) !void {
        const guard = self.state.lock(self.io);
        defer guard.unlock(self.io);
        const deadline: Io.Clock.Timestamp = .{
            .raw = Io.Timestamp.now(self.io, .awake).addDuration(.fromSeconds(5)),
            .clock = .awake,
        };
        while (guard.value.infos < target) {
            try guard.waitTimeout(self.io, .{ .deadline = deadline });
        }
    }

    fn waitErrors(self: *TestNoticeWaiter, target: usize) !void {
        const guard = self.state.lock(self.io);
        defer guard.unlock(self.io);
        const deadline: Io.Clock.Timestamp = .{
            .raw = Io.Timestamp.now(self.io, .awake).addDuration(.fromSeconds(5)),
            .clock = .awake,
        };
        while (guard.value.errors < target) {
            try guard.waitTimeout(self.io, .{ .deadline = deadline });
        }
    }
};

test "jig.after runs its callback once with current ctx.now and no ctx.agent" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();

        var clock: std.atomic.Value(i64) = .init(1_700_000_000_000);
        t.host.now_ms = &clock;

        var waiter: TestNoticeWaiter = .{ .io = io };
        t.host.sink = .{ .ctx = &waiter, .send = TestNoticeWaiter.send };

        try t.loadClean(
            \\fires = 0
            \\seen_now = nil
            \\seen_agent = "unset"
            \\local h = jig.after(0.01, function(ctx)
            \\  fires = fires + 1
            \\  seen_now = ctx.now
            \\  seen_agent = ctx.agent
            \\  jig.notify("fired")
            \\end)
            \\assert(type(h) == "table" and type(h.cancel) == "function")
        );
        clock.store(1_700_000_123_500, .release);
        try waiter.waitInfos(1);
        try t.loadClean("assert(fires == 1 and seen_now == 1700000123.5 and seen_agent == nil)");
    }
}

test "jig.every repeats until cancel and missed ticks run once" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();

        var timer_clock: std.atomic.Value(i64) = .init(1_000_000_000);
        t.host.setTimerClock(&timer_clock);

        var waiter: TestNoticeWaiter = .{ .io = io };
        t.host.sink = .{ .ctx = &waiter, .send = TestNoticeWaiter.send };

        try t.loadClean(
            \\ticks = 0
            \\timer = jig.every(10, function()
            \\  ticks = ticks + 1
            \\  jig.notify("tick")
            \\end)
        );
        timer_clock.store(1_000_000_000 + 50 * std.time.ns_per_s, .release);
        t.host.lua_actor.wake();
        try waiter.waitInfos(1);
        try t.loadClean("assert(ticks == 1)");

        timer_clock.store(1_000_000_000 + 59 * std.time.ns_per_s, .release);
        t.host.lua_actor.wake();
        try t.loadClean("assert(ticks == 1)");

        timer_clock.store(1_000_000_000 + 60 * std.time.ns_per_s, .release);
        t.host.lua_actor.wake();
        try waiter.waitInfos(2);

        try t.loadClean("timer:cancel(); timer:cancel()");
        timer_clock.store(1_000_000_000 + 200 * std.time.ns_per_s, .release);
        t.host.lua_actor.wake();
        try t.loadClean("assert(ticks == 2)");
    }
}

test "canceling jig.after before it fires prevents execution" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();

        var timer_clock: std.atomic.Value(i64) = .init(1_000_000_000);
        t.host.setTimerClock(&timer_clock);

        try t.loadClean(
            \\ran = false
            \\local h = jig.after(5, function() ran = true end)
            \\h:cancel()
        );
        timer_clock.store(1_000_000_000 + 60 * std.time.ns_per_s, .release);
        t.host.lua_actor.wake();
        try t.loadClean("assert(ran == false)");
    }
}

test "a timer error reports a notice and jig.every keeps ticking" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();

        var timer_clock: std.atomic.Value(i64) = .init(1_000_000_000);
        t.host.setTimerClock(&timer_clock);

        var waiter: TestNoticeWaiter = .{ .io = io };
        t.host.sink = .{ .ctx = &waiter, .send = TestNoticeWaiter.send };

        try t.loadClean(
            \\calls = 0
            \\h = jig.every(1, function()
            \\  calls = calls + 1
            \\  if calls == 1 then error("boom") end
            \\  jig.notify("recovered")
            \\  h:cancel()
            \\end)
        );
        timer_clock.store(1_000_000_000 + 2 * std.time.ns_per_s, .release);
        t.host.lua_actor.wake();
        try waiter.waitErrors(1);
        try testing.expect(
            std.mem.find(
                u8,
                waiter.state.inner.last_err[0..waiter.state.inner.last_err_len],
                "boom",
            ) != null,
        );
        try t.loadClean("assert(calls == 1)");

        timer_clock.store(1_000_000_000 + 4 * std.time.ns_per_s, .release);
        t.host.lua_actor.wake();
        try waiter.waitInfos(1);
        try t.loadClean("assert(calls == 2)");
    }
}

test "timers reject bad arguments, enforce the active cap, and stop on host destroy" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();

        try t.loadClean(
            \\assert(not pcall(jig.after, -1, function() end))
            \\assert(not pcall(jig.after, 0 / 0, function() end))
            \\assert(not pcall(jig.after, math.huge, function() end))
            \\assert(not pcall(jig.after, "1", function() end))
            \\assert(not pcall(jig.after, 1, "not a function"))
            \\assert(not pcall(jig.every, 0, function() end))
            \\assert(not pcall(jig.every, -5, function() end))
            \\local handles = {}
            \\for i = 1, 256 do
            \\  handles[i] = jig.after(3600, function() end)
            \\end
            \\local ok, err = pcall(jig.after, 3600, function() end)
            \\assert(not ok and err:find("too many timers", 1, true))
            \\handles[1]:cancel()
            \\local replacement = jig.after(3600, function() end)
            \\assert(replacement ~= nil)
        );
    }
}

test "timers registered before startBackground do not fire until startBackground is called" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        var builder = try registry.Registry.Builder.init(arena_state.allocator());
        const host = try Host.create(testing.allocator, io, &builder, .{});
        defer host.destroy();

        var timer_clock: std.atomic.Value(i64) = .init(1_000_000_000);
        host.setTimerClock(&timer_clock);

        var waiter: TestNoticeWaiter = .{ .io = io };
        host.sink = .{ .ctx = &waiter, .send = TestNoticeWaiter.send };

        try host.loadSource(
            \\fired = false
            \\jig.after(0, function()
            \\  fired = true
            \\  jig.notify("started")
            \\end)
        , "@init.lua");
        timer_clock.store(1_000_000_000 + 10 * std.time.ns_per_s, .release);
        host.lua_actor.wake();
        try host.loadSource("assert(fired == false)", "=check");

        host.startBackground();
        try waiter.waitInfos(1);
        try host.loadSource("assert(fired == true)", "=check");
    }
}

test "jig.vars reads and writes agent variables when agent is specified" {
    var t: TestHost = undefined;
    try t.init(testing.io, .{});
    defer t.deinit();

    const Agents = struct {
        root: Vars,
        child: Vars,
        persisted: bool = false,

        const Self = @This();

        fn of(ctx: *anyopaque, agent: []const u8) Host.CoreHooks.AgentVarError!*Vars {
            const self: *Self = @ptrCast(@alignCast(ctx));
            if (protocol.matchesAgentId("s", agent)) return &self.root;
            if (protocol.matchesAgentId("s/1", agent)) return &self.child;
            return error.UnknownAgent;
        }

        fn get(
            ctx: *anyopaque,
            arena: Allocator,
            agent: []const u8,
            name: []const u8,
        ) Host.CoreHooks.AgentVarError!?[]const u8 {
            return (try of(ctx, agent)).get(arena, name);
        }

        fn set(
            ctx: *anyopaque,
            agent: []const u8,
            name: []const u8,
            json: ?[]const u8,
            persist: bool,
        ) Host.CoreHooks.AgentVarError!void {
            const self: *Self = @ptrCast(@alignCast(ctx));
            const target = try of(ctx, agent);
            if (persist) self.persisted = true;
            try target.set(name, json, persist);
        }

        fn list(ctx: *anyopaque, arena: Allocator, agent: []const u8) Host.CoreHooks.AgentVarError![]const u8 {
            return (try of(ctx, agent)).snapshot(arena);
        }
    };
    var fake: Agents = .{
        .root = .init(testing.allocator, testing.io),
        .child = .init(testing.allocator, testing.io),
    };
    defer fake.root.deinit();
    defer fake.child.deinit();

    try t.loadClean(
        \\assert(jig.vars.set("pre_core", "ok") == true)
        \\assert(jig.vars.get("pre_core") == "ok")
        \\local v, err = jig.vars.get("x", { agent = "s" })
        \\assert(v == nil and err == "no active session")
        \\local ok, serr = jig.vars.set("x", 1, { agent = "s" })
        \\assert(ok == nil and serr == "no active session")
        \\local l, lerr = jig.vars.list({ agent = "s" })
        \\assert(l == nil and lerr == "no active session")
    );

    t.host.core = .{
        .ctx = &fake,
        .agent_var = Agents.get,
        .set_agent_var = Agents.set,
        .agent_vars = Agents.list,
    };

    try t.loadClean(
        \\assert(jig.vars.set("shared", "session") == true)
        \\jig.on("turn_start", function(ctx)
        \\  if not ctx.agent then
        \\    jig.vars.set("without_agent", true)
        \\    return
        \\  end
        \\  local opts = { agent = ctx.agent.id }
        \\  assert(jig.vars.get("shared", opts) == nil)
        \\  assert(next(jig.vars.list(opts)) == nil)
        \\  assert(jig.vars.set("phase", { ctx.agent.id, 1 }, opts) == true)
        \\  assert(jig.vars.set("gone", 1, opts) == true)
        \\  assert(jig.vars.set("gone", nil, opts) == true)
        \\  assert(jig.vars.set("nulled", 1, opts) == true)
        \\  assert(jig.vars.set("nulled", jig.json.null, opts) == true)
        \\  assert(jig.vars.get("nulled", opts) == nil)
        \\  assert(jig.vars.get("phase", opts)[2] == 1)
        \\  local listed = jig.vars.list(opts)
        \\  assert(listed.phase[2] == 1 and listed.gone == nil and listed.nulled == nil)
        \\  assert(not pcall(jig.vars.set, "phase", 1, { agent = ctx.agent.id, keep = true }))
        \\  assert(not pcall(jig.vars.get, 1, opts))
        \\  assert(not pcall(jig.vars.get, "phase", { agent = ctx.agent.id, persist = true }))
        \\  assert(not pcall(jig.vars.list, { persist = true }))
        \\  assert(not pcall(jig.vars.set, "\xff", 1, opts))
        \\  assert(not pcall(jig.vars.get, "\xff", opts))
        \\  assert(jig.vars.set("checked", true, opts) == true)
        \\  local mv, merr = jig.vars.get("x", { agent = "missing" })
        \\  assert(mv == nil and merr == "unknown agent missing")
        \\  local mo, mserr = jig.vars.set("x", 1, { agent = "" })
        \\  assert(mo == nil and mserr == "unknown agent")
        \\  local ml, mlerr = jig.vars.list({ agent = "missing" })
        \\  assert(ml == nil and mlerr == "unknown agent missing")
        \\end)
        \\jig.on("turn_end", function(ctx)
        \\  jig.vars.set("phase", nil, { agent = ctx.agent.id })
        \\  jig.vars.set("ticket", "T-1", { agent = "/1", persist = true })
        \\end)
    );
    const made = t.builder.registry();
    const agent: agents.Definition = .{ .name = "default", .description = "" };
    made.turnStart(.{}, null, null);
    const without_agent = try t.host.vars.get(testing.allocator, "without_agent");
    defer if (without_agent) |text| testing.allocator.free(text);
    try testing.expectEqualStrings("true", without_agent.?);
    made.turnStart(.{ .agent_id = "s", .agent = &agent }, null, null);
    made.turnStart(.{ .agent_id = "s/1", .agent = &agent }, null, null);
    try testing.expect(!fake.persisted);
    made.turnEnd(.{ .agent_id = "s/1", .agent = &agent }, null);

    const root = try fake.root.snapshot(testing.allocator);
    defer testing.allocator.free(root);
    try testing.expectEqualStrings("{\"phase\":[\"s\",1],\"checked\":true}", root);
    const child = try fake.child.snapshot(testing.allocator);
    defer testing.allocator.free(child);
    try testing.expectEqualStrings("{\"checked\":true,\"ticket\":\"T-1\"}", child);
    try testing.expect(fake.persisted);
}

test "ctx.after is absent without an agent and delivers agent context when bound" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();

        var timer_clock: std.atomic.Value(i64) = .init(1_000_000_000);
        t.host.setTimerClock(&timer_clock);

        var waiter: TestNoticeWaiter = .{ .io = io };
        t.host.sink = .{ .ctx = &waiter, .send = TestNoticeWaiter.send };

        const FakeAgents = struct {
            alive_a: std.atomic.Value(bool) = .init(true),
            alive_b: std.atomic.Value(bool) = .init(true),
            def: agents.Definition = .{ .name = "default", .description = "root" },

            const Self = @This();

            fn metadata(ctx: *anyopaque, arena: Allocator, id: []const u8) Allocator.Error!?tools.Context.Metadata {
                const self: *Self = @ptrCast(@alignCast(ctx));
                if (std.mem.eql(u8, id, "sess-a")) {
                    if (!self.alive_a.load(.acquire)) return null;
                    return .{
                        .session = try arena.dupe(u8, "sess-a"),
                        .cwd = try arena.dupe(u8, "/work/a"),
                        .agent = &self.def,
                        .agent_id = try arena.dupe(u8, "sess-a"),
                        .model = try arena.dupe(u8, "fake/model-a"),
                    };
                }
                if (std.mem.eql(u8, id, "sess-b")) {
                    if (!self.alive_b.load(.acquire)) return null;
                    return .{
                        .session = try arena.dupe(u8, "sess-b"),
                        .cwd = try arena.dupe(u8, "/work/b"),
                        .agent = &self.def,
                        .agent_id = try arena.dupe(u8, "sess-b"),
                        .model = try arena.dupe(u8, "fake/model-b"),
                    };
                }
                return null;
            }
        };
        var fake: FakeAgents = .{};
        t.host.core = .{ .ctx = &fake, .agent_metadata = FakeAgents.metadata };

        try t.loadClean(
            \\ui_has_after = "unset"
            \\jig_after_has_ctx_after = "unset"
            \\seen = {}
            \\jig.on("ui_attach", function(ctx)
            \\  ui_has_after = ctx.after ~= nil
            \\end)
            \\jig.after(1, function(ctx)
            \\  jig_after_has_ctx_after = ctx.after ~= nil
            \\  jig.notify("plain")
            \\end)
            \\jig.on("turn_end", function(ctx)
            \\  assert(type(ctx.after) == "function")
            \\  local id = ctx.agent.id
            \\  ctx.after(10, function(tctx)
            \\    seen[id] = {
            \\      agent_id = tctx.agent and tctx.agent.id,
            \\      cwd = tctx.cwd,
            \\      model = tctx.model,
            \\      has_after = type(tctx.after) == "function",
            \\    }
            \\    jig.notify("bound:" .. id)
            \\  end)
            \\end)
        );

        _ = try t.uiOptions();
        const made = t.builder.registry();
        made.turnEnd(.{ .session = "sess-a", .cwd = "/work/a", .agent = &fake.def, .agent_id = "sess-a" }, t.host.sink);
        made.turnEnd(.{ .session = "sess-b", .cwd = "/work/b", .agent = &fake.def, .agent_id = "sess-b" }, t.host.sink);

        fake.alive_b.store(false, .release);

        timer_clock.store(1_000_000_000 + 20 * std.time.ns_per_s, .release);
        t.host.lua_actor.wake();
        try waiter.waitInfos(2);

        try t.loadClean(
            \\assert(ui_has_after == false)
            \\assert(jig_after_has_ctx_after == false)
            \\assert(seen["sess-a"] ~= nil)
            \\assert(seen["sess-a"].agent_id == "sess-a")
            \\assert(seen["sess-a"].cwd == "/work/a")
            \\assert(seen["sess-a"].model == "fake/model-a")
            \\assert(seen["sess-a"].has_after == true)
            \\assert(seen["sess-b"] == nil)
        );
    }
}

/// Two agents with the IDs `sess-a` and `sess-b`.
const TestAgents = struct {
    def: agents.Definition = .{ .name = "default", .description = "root" },

    fn metadata(ctx: *anyopaque, arena: Allocator, id: []const u8) Allocator.Error!?tools.Context.Metadata {
        const self: *TestAgents = @ptrCast(@alignCast(ctx));
        if (!std.mem.startsWith(u8, id, "sess-")) return null;
        return try self.of(arena, id);
    }

    fn of(self: *TestAgents, arena: Allocator, id: []const u8) Allocator.Error!tools.Context.Metadata {
        const copy = try arena.dupe(u8, id);
        return .{ .session = copy, .cwd = "/work", .agent = &self.def, .agent_id = copy };
    }

    fn endTurn(self: *TestAgents, t: *TestHost, id: []const u8) !void {
        const made = t.builder.registry();
        made.turnEnd(try self.of(t.dir.arena(), id), t.host.sink);
    }
};

test "a task from ctx.async.start continues after its callback returns, with a new ctx for the agent" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        var waiter: TestNoticeWaiter = .{ .io = io };
        t.host.sink = .{ .ctx = &waiter, .send = TestNoticeWaiter.send };
        var fake: TestAgents = .{};
        t.host.core = .{ .ctx = &fake, .agent_metadata = TestAgents.metadata };

        try t.loadClean(
            \\order = {}
            \\jig.on("turn_end", function(ctx)
            \\  ctx.async.start(function(tctx)
            \\    order[#order + 1] = "start"
            \\    assert(tctx ~= ctx and tctx.agent.id == ctx.agent.id)
            \\    jig.time.sleep(2)
            \\    order[#order + 1] = "end"
            \\    jig.notify("finished")
            \\  end)
            \\  order[#order + 1] = "hook"
            \\end)
        );
        try fake.endTurn(&t, "sess-a");
        try t.loadClean("assert(order[1] == 'hook' and order[3] == nil)");
        try waiter.waitInfos(1);
        try t.loadClean("assert(table.concat(order, ' ') == 'hook start end')");
    }
}

test "an agent stop cancels the tasks of that agent only" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        var waiter: TestNoticeWaiter = .{ .io = io };
        t.host.sink = .{ .ctx = &waiter, .send = TestNoticeWaiter.send };
        var fake: TestAgents = .{};
        t.host.core = .{ .ctx = &fake, .agent_metadata = TestAgents.metadata };

        try t.loadClean(
            \\finished, tasks = {}, {}
            \\jig.on("turn_end", function(ctx)
            \\  local id = ctx.agent.id
            \\  tasks[id] = ctx.async.start(function()
            \\    jig.time.sleep(2)
            \\    finished[id] = true
            \\    jig.notify(id)
            \\  end)
            \\end)
        );
        try fake.endTurn(&t, "sess-a");
        try fake.endTurn(&t, "sess-b");
        t.builder.registry().agentStop("sess-a");
        try waiter.waitInfos(1);
        try t.loadClean(
            \\assert(finished["sess-b"] and not finished["sess-a"])
            \\assert(tasks["sess-a"]:done())
        );
    }
}

test "stopping a host's background work cancels its tasks, and a later task is canceled at once" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();

        try t.loadClean(
            \\closed, finished = false, false
            \\jig.tool {
            \\  name = "begin",
            \\  advance = function(ctx)
            \\    task = ctx.async.start(function()
            \\      local guard <close> = setmetatable({}, { __close = function() closed = true end })
            \\      jig.time.sleep(2)
            \\      finished = true
            \\    end)
            \\    jig.time.sleep(0.01)
            \\    return tostring(task:done())
            \\  end,
            \\}
        );
        try testing.expectEqualStrings("false", t.call("begin", "{}").text);
        try testing.expect(!t.host.backgroundIdle());
        try testing.expect(t.host.stopBackground(null));
        try t.loadClean("assert(closed and not finished and task:done())");
        try testing.expectEqualStrings("true", t.call("begin", "{}").text);
        try testing.expect(t.host.backgroundIdle());
    }
}

test "an interrupt of a tool call cancels its combinators and closed tasks, but not a task it waits for" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        var waiter: TestNoticeWaiter = .{ .io = io };
        t.host.sink = .{ .ctx = &waiter, .send = TestNoticeWaiter.send };

        try t.loadClean(
            \\finished = {}
            \\local function work(name, seconds)
            \\  return function()
            \\    jig.time.sleep(seconds)
            \\    finished[name] = true
            \\    if name == "started" then jig.notify("started") end
            \\  end
            \\end
            \\jig.tool {
            \\  name = "hold",
            \\  advance = function(ctx, args)
            \\    if args.how == "all" then
            \\      ctx.async.all(work("all", 5))
            \\    elseif args.how == "close" then
            \\      local task <close> = ctx.async.start(work("close", 5))
            \\      task:wait()
            \\    else
            \\      ctx.async.start(work("started", 3)):wait()
            \\    end
            \\  end,
            \\}
        );
        const Aborter = struct {
            fn run(run_io: Io, abort: *Latch) void {
                run_io.sleep(.fromSeconds(1), .awake) catch return;
                abort.set(run_io);
            }
        };
        for ([_][]const u8{ "all", "close", "wait" }) |how| {
            t.dir.abort = .{};
            var aborter = try io.concurrent(Aborter.run, .{ io, &t.dir.abort });
            defer aborter.cancel(io);
            const args = try t.dir.arena().print("{{\"how\":\"{s}\"}}", .{how});
            const result = t.call("hold", args);
            try testing.expect(result.is_error);
            try testing.expect(std.mem.find(u8, result.text, "interrupted") != null);
        }
        try waiter.waitInfos(1);
        try t.loadClean("assert(finished.started and not finished.all and not finished.close)");
    }
}

test "a canceled task does not block other callbacks while its background work stops" {
    const Work = struct {
        const Self = @This();
        host: *Host,
        owned: Host.Job.Owned = .{ .end = end },
        gate: Io.Event = .unset,
        timed_out: std.atomic.Value(bool) = .init(false),

        fn hold(state_or_null: ?State) callconv(.c) c_int {
            const state = state_or_null orelse return 0;
            const self: *Self = @ptrCast(@alignCast(c.lua_touserdata(state, c.lua_upvalueindex(1)) orelse return 0));
            self.host.own(&self.owned);
            return 0;
        }

        fn end(ptr: *Host.Job.Owned, io: Io) void {
            const self: *Self = @fieldParentPtr("owned", ptr);
            self.gate.waitTimeout(io, .{ .duration = .{ .raw = .fromSeconds(2), .clock = .awake } }) catch {
                self.timed_out.store(true, .release);
            };
        }
    };
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        var work: Work = .{ .host = t.host };
        c.lua_pushlightuserdata(t.host.vm.state, &work);
        c.lua_pushcclosure(t.host.vm.state, Work.hold, 1);
        c.lua_setglobal(t.host.vm.state, "hold");

        try t.loadClean(
            \\jig.tool {
            \\  name = "cancel_task",
            \\  advance = function(ctx)
            \\    local task = ctx.async.start(function() hold(); jig.time.sleep(10) end)
            \\    jig.time.sleep(0.01)
            \\    task:cancel()
            \\    return "canceled"
            \\  end,
            \\}
            \\jig.tool { name = "ping", advance = function() jig.time.sleep(0.5); return "pong" end }
        );
        try testing.expectEqualStrings("canceled", t.call("cancel_task", "{}").text);
        try testing.expectEqualStrings("pong", t.call("ping", "{}").text);
        try testing.expect(!work.timed_out.load(.acquire));
        work.gate.set(io);
        try testing.expect(t.host.stopBackground(null));
        try testing.expect(!work.timed_out.load(.acquire));
    }
}

test "a failed task shows a notice unless a callback waits for it" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();

        try t.loadClean(
            \\jig.tool {
            \\  name = "fail",
            \\  advance = function(ctx)
            \\    local ok, err = ctx.async.start(function() error("waited", 0) end):wait()
            \\    assert(not ok and err == "waited")
            \\    local canceled = ctx.async.start(function() jig.time.sleep(5) end)
            \\    canceled:cancel()
            \\    ctx.async.start(function() error("alone", 0) end)
            \\    jig.time.sleep(1)
            \\    return "ok"
            \\  end,
            \\}
        );
        const before = t.host.notices.items.len;
        try testing.expectEqualStrings("ok", t.call("fail", "{}").text);
        const shown = t.host.notices.items[before..];
        try testing.expectEqual(1, shown.len);
        try testing.expectEqualStrings("alone", shown[0].text);
    }
}

test "ctx.async works without an agent" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        var waiter: TestNoticeWaiter = .{ .io = io };
        t.host.sink = .{ .ctx = &waiter, .send = TestNoticeWaiter.send };

        try t.loadClean(
            \\jig.after(0, function(ctx)
            \\  assert(ctx.agent == nil)
            \\  local results = ctx.async.all(function() return 1 end, function() return 2 end)
            \\  assert(results[1] == 1 and results[2] == 2)
            \\  ctx.async.start(function(tctx)
            \\    assert(tctx.agent == nil)
            \\    jig.notify("ran")
            \\  end)
            \\end)
        );
        try waiter.waitInfos(1);
    }
}

test "ctx.usage returns usage for the agent's tree and nil outside an agent" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();

        const TwoTrees = struct {
            def: agents.Definition = .{ .name = "default", .description = "root" },
            count: u32 = 0,

            fn send(
                ptr: *anyopaque,
                arena: Allocator,
                _: ?[]const u8,
                _: []const []const u8,
                payload: *const Core.Sending.Payload,
                _: bool,
            ) tools.Result {
                const Self = @This();
                const self: *Self = @ptrCast(@alignCast(ptr));
                if (std.mem.eql(u8, payload.name, "test.sample") and payload.data != null and payload.text.len == 0) {
                    self.count += 1;
                }
                return tools.plainResult(arena, "sent", false);
            }

            fn fill(
                _: *anyopaque,
                arena: Allocator,
                target_agent: ?[]const u8,
                status: *ui_status.Status,
                agent_only: bool,
            ) Allocator.Error!bool {
                _ = agent_only;
                const agent = target_agent orelse "tree-a";
                if (std.mem.eql(u8, agent, "tree-a")) {
                    status.usage = .{ .input = 100, .output = 25, .cache_read = 50, .cache_write = 10 };
                    status.cost = .{ .usd = 0.25, .unpriced = 0 };
                    status.context = .{ .tokens = 12000, .window = 20000 };
                    status.models = try arena.dupe(ui_status.ModelUse, &.{.{
                        .name = try arena.dupe(u8, "p/a"),
                        .usage = status.usage,
                        .cost = 0.25,
                    }});
                    return true;
                }
                if (std.mem.eql(u8, agent, "tree-b")) {
                    status.usage = .{ .input = 500, .output = 80 };
                    status.cost = .{ .usd = 1.5, .unpriced = 0 };
                    status.context = .{ .tokens = 4000, .window = 100000 };
                    status.models = &.{};
                    return true;
                }
                return false;
            }
        };
        var trees: TwoTrees = .{};
        t.host.core = .{ .ctx = &trees, .send = TwoTrees.send, .fill_usage = TwoTrees.fill };

        try t.loadClean(
            \\got = {}
            \\jig.on("turn_end", function(ctx)
            \\  assert(not pcall(ctx.post, { name = "x", data = {} }))
            \\  assert(not pcall(ctx.post, { name = "jig.x", data = {} }))
            \\  assert(not pcall(jig.usage, "invalid"))
            \\  assert(not pcall(jig.usage, "agent"))
            \\  assert(not pcall(jig.usage, { include_children = "no" }))
            \\  assert(not pcall(jig.usage, { bogus = true }))
            \\  local self_u, self_err = jig.usage({ agent = ctx.agent.id, include_children = false })
            \\  assert(self_u ~= nil or (ctx.agent.id == "gone" and self_err == "unknown agent gone"))
            \\  ctx.post({ name = "test.sample", data = ctx.agent.id })
            \\  got[ctx.agent.id] = jig.usage({ agent = ctx.agent.id })
            \\end)
        );
        _ = try t.uiOptions();
        const made = t.builder.registry();
        made.turnEnd(.{ .session = "tree-a", .cwd = "/a", .agent = &trees.def, .agent_id = "tree-a" }, t.host.sink);
        made.turnEnd(.{ .session = "tree-b", .cwd = "/b", .agent = &trees.def, .agent_id = "tree-b" }, t.host.sink);
        made.turnEnd(.{ .session = "gone", .cwd = "/c", .agent = &trees.def, .agent_id = "gone" }, t.host.sink);

        try testing.expectEqual(3, trees.count);
        try t.loadClean(
            \\assert(got["tree-a"].input == 100 and got["tree-a"].output == 25)
            \\assert(got["tree-a"].context.tokens == 12000 and got["tree-a"].context.window == 20000)
            \\assert(got["tree-a"].models["p/a"].input == 100)
            \\assert(got["tree-b"].input == 500 and got["tree-b"].context.tokens == 4000)
            \\assert(got["gone"] == nil)
        );
    }
}

test "ctx.post validates options and forwards recipients and payload" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();

        const Capture = struct {
            calls: usize = 0,
            agent: []const u8 = "",
            to: [][]const u8 = &.{},
            name: []const u8 = "",
            text: []const u8 = "",
            data: []const u8 = "",
            visibility: Journal.Post.Visibility = .both,
            wake: bool = true,
            interrupt: bool = false,
            fail: bool = false,
            fail_id: []const u8 = "s1/99",
            def: agents.Definition = .{ .name = "default", .description = "root" },

            const Self = @This();

            fn send(
                ctx: *anyopaque,
                arena: Allocator,
                agent: ?[]const u8,
                to: []const []const u8,
                payload: *const Core.Sending.Payload,
                interrupt: bool,
            ) tools.Result {
                const self: *Self = @ptrCast(@alignCast(ctx));
                self.calls += 1;
                self.agent = if (agent) |id| testing.allocator.dupe(u8, id) catch unreachable else "";
                const copy = testing.allocator.alloc([]const u8, to.len) catch unreachable;
                for (to, copy) |id, *dst| dst.* = testing.allocator.dupe(u8, id) catch unreachable;
                self.to = copy;
                const post = payload.*;
                self.name = testing.allocator.dupe(u8, post.name) catch unreachable;
                self.text = testing.allocator.dupe(u8, post.text) catch unreachable;
                self.data = if (post.data) |d| testing.allocator.dupe(u8, d) catch unreachable else "";
                self.visibility = post.visibility;
                self.wake = post.wake;
                self.interrupt = interrupt;
                if (self.fail) return tools.plainResult(arena, "not sent: no agent s1/9", true);
                for (to) |id| {
                    if (std.mem.eql(u8, id, self.fail_id)) {
                        return tools.plainResult(arena, "not sent to agent s1/9: there is no agent s1/9", true);
                    }
                }
                return tools.plainResult(arena, "sent", false);
            }

            fn reset(self: *Self) void {
                testing.allocator.free(self.agent);
                for (self.to) |id| testing.allocator.free(id);
                testing.allocator.free(self.to);
                testing.allocator.free(self.name);
                testing.allocator.free(self.text);
                testing.allocator.free(self.data);
                self.* = .{};
            }
        };
        var cap: Capture = .{};
        defer cap.reset();
        t.host.core = .{ .ctx = &cap, .send = Capture.send };

        try t.loadClean(
            \\step = 0
            \\jig.on("turn_end", function(ctx)
            \\  step = step + 1
            \\  if step == 1 then
            \\    assert(ctx.post({ to = "s1/2", text = "one" }) == true)
            \\  elseif step == 2 then
            \\    local ok = ctx.post({
            \\      to = { "s1/1", "s1/3" }, name = "watch.changed", text = "two", delivery = "interrupt",
            \\    })
            \\    assert(ok == true)
            \\  elseif step == 3 then
            \\    assert(ctx.post({ to = "s1/9", name = "test.sample", data = { a = 1 }, text = "later",
            \\      visibility = "agent", delivery = "defer" }) == true)
            \\  elseif step == 4 then
            \\    assert(not pcall(ctx.post, { to = 1, text = "x" }))
            \\    assert(not pcall(ctx.post, { to = "", text = "x" }))
            \\    assert(not pcall(ctx.post, { to = "s1/1" }))
            \\    assert(not pcall(ctx.post, { to = "s1/1", text = "" }))
            \\    assert(not pcall(ctx.post, { to = { 1 }, text = "x" }))
            \\    assert(not pcall(ctx.post, { to = { "" }, text = "x" }))
            \\    assert(not pcall(ctx.post, { to = "s1/1", text = "x", delivery = "yes" }))
            \\    assert(not pcall(ctx.post, { to = "s1/1", text = "x", visibility = "none" }))
            \\    assert(not pcall(ctx.post, { to = "s1/1", data = 1, delivery = "queue" }))
            \\    assert(not pcall(ctx.post, { to = "s1/1", data = 1, visibility = "agent" }))
            \\    assert(not pcall(ctx.post, { to = "s1/1", text = "x", visible = false }))
            \\    assert(not pcall(ctx.post, { to = "s1/1", text = "x", visibility = "user", delivery = "defer" }))
            \\    assert(not pcall(ctx.post, { name = "bare", data = 1 }))
            \\    assert(not pcall(ctx.post, { name = "jig.x", data = 1 }))
            \\    assert(not pcall(ctx.post, "x"))
            \\    assert(not pcall(ctx.post, {}))
            \\  elseif step == 5 then
            \\    local ok, err = ctx.post({ to = "s1/1", text = "x" })
            \\    assert(ok == nil and err == "not sent: no agent s1/9", tostring(err))
            \\  elseif step == 6 then
            \\    local ok, err = ctx.post({ to = { "s1/1", "s1/9" }, text = "x" })
            \\    assert(ok == nil and tostring(err):find("not sent to agent s1/9", 1, true), tostring(err))
            \\  end
            \\end)
        );
        const made = t.builder.registry();
        const meta: tools.Context.Metadata = .{ .session = "s1", .cwd = "/w", .agent = &cap.def, .agent_id = "s1/4" };

        made.turnEnd(meta, t.host.sink);
        try testing.expectEqualStrings("s1/4", cap.agent);
        try testing.expectEqual(@as(usize, 1), cap.to.len);
        try testing.expectEqualStrings("s1/2", cap.to[0]);
        try testing.expectEqualStrings("", cap.name);
        try testing.expectEqualStrings("one", cap.text);
        try testing.expectEqualStrings("", cap.data);
        try testing.expectEqual(Journal.Post.Visibility.both, cap.visibility);
        try testing.expect(cap.wake);
        try testing.expect(!cap.interrupt);
        cap.reset();

        made.turnEnd(meta, t.host.sink);
        try testing.expectEqual(@as(usize, 2), cap.to.len);
        try testing.expectEqualStrings("s1/1", cap.to[0]);
        try testing.expectEqualStrings("s1/3", cap.to[1]);
        try testing.expectEqualStrings("watch.changed", cap.name);
        try testing.expectEqualStrings("two", cap.text);
        try testing.expectEqualStrings("", cap.data);
        try testing.expect(cap.interrupt);
        try testing.expect(cap.wake);
        cap.reset();

        made.turnEnd(meta, t.host.sink);
        try testing.expectEqual(@as(usize, 1), cap.to.len);
        try testing.expectEqualStrings("s1/9", cap.to[0]);
        try testing.expectEqualStrings("test.sample", cap.name);
        try testing.expectEqualStrings("later", cap.text);
        try testing.expectEqualStrings("{\"a\":1}", cap.data);
        try testing.expectEqual(Journal.Post.Visibility.agent, cap.visibility);
        try testing.expect(!cap.wake);
        try testing.expect(!cap.interrupt);
        cap.reset();

        made.turnEnd(meta, t.host.sink);
        try testing.expectEqual(@as(usize, 0), cap.calls);
        try testing.expectEqualStrings("", cap.agent);
        try testing.expectEqual(@as(usize, 0), cap.to.len);
        try testing.expectEqualStrings("", cap.name);
        try testing.expectEqualStrings("", cap.text);
        try testing.expectEqualStrings("", cap.data);

        cap.fail = true;
        made.turnEnd(meta, t.host.sink);
        try testing.expectEqual(@as(usize, 1), cap.calls);
        cap.reset();
        cap.fail_id = "s1/9";
        made.turnEnd(meta, t.host.sink);
        try testing.expectEqual(@as(usize, 1), cap.calls);
        try t.loadClean("assert(step == 6)");
    }
}
test "ctx.compact validates options, returns false without an agent, and forwards instructions" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();

        const Capture = struct {
            calls: usize = 0,
            last_agent: [32]u8 = undefined,
            last_agent_len: usize = 0,
            last_instructions: [64]u8 = undefined,
            last_instructions_len: usize = 0,
            allow: bool = true,
            def: agents.Definition = .{ .name = "default", .description = "root" },

            const Self = @This();

            fn compact(ctx: *anyopaque, agent: []const u8, instructions: []const u8) bool {
                const self: *Self = @ptrCast(@alignCast(ctx));
                self.calls += 1;
                const an = @min(agent.len, self.last_agent.len);
                @memcpy(self.last_agent[0..an], agent[0..an]);
                self.last_agent_len = an;
                const in = @min(instructions.len, self.last_instructions.len);
                @memcpy(self.last_instructions[0..in], instructions[0..in]);
                self.last_instructions_len = in;
                return self.allow;
            }
        };
        var cap: Capture = .{};
        t.host.core = .{ .ctx = &cap, .compact = Capture.compact };

        try t.loadClean(
            \\ui_ok = "unset"
            \\res_default = nil
            \\res_custom = nil
            \\res_busy = nil
            \\jig.on("ui_attach", function(ctx)
            \\  ui_ok = ctx.compact()
            \\end)
            \\jig.on("turn_end", function(ctx)
            \\  assert(not pcall(ctx.compact, "bad"))
            \\  assert(not pcall(ctx.compact, { instructions = 123 }))
            \\  assert(not pcall(ctx.compact, { unknown = true }))
            \\  local ok_num, err_num = pcall(ctx.compact, { "positional" })
            \\  assert(not ok_num and err_num:find("ctx.compact: a name must be a string", 1, true))
            \\  if res_default == nil then
            \\    res_default = ctx.compact()
            \\  elseif res_custom == nil then
            \\    res_custom = ctx.compact({ instructions = "keep test names" })
            \\  else
            \\    res_busy = ctx.compact()
            \\  end
            \\end)
        );
        _ = try t.uiOptions();
        const made = t.builder.registry();
        const meta: tools.Context.Metadata = .{ .session = "s1", .cwd = "/w", .agent = &cap.def, .agent_id = "s1" };
        made.turnEnd(meta, t.host.sink);
        try testing.expectEqual(@as(usize, 1), cap.calls);
        try testing.expectEqualStrings("s1", cap.last_agent[0..cap.last_agent_len]);
        try testing.expectEqualStrings("", cap.last_instructions[0..cap.last_instructions_len]);

        made.turnEnd(meta, t.host.sink);
        try testing.expectEqual(@as(usize, 2), cap.calls);
        try testing.expectEqualStrings("keep test names", cap.last_instructions[0..cap.last_instructions_len]);

        cap.allow = false;
        made.turnEnd(meta, t.host.sink);
        try t.loadClean("assert(ui_ok == false and res_default == true and res_custom == true and res_busy == false)");
    }
}

test "ctx.compact compacts an idle tree with instructions and returns false while busy" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();

        var timer_clock: std.atomic.Value(i64) = .init(1_000_000_000);
        t.host.setTimerClock(&timer_clock);

        try t.loadClean(
            \\busy_compact = "unset"
            \\idle_compact = "unset"
            \\jig.on("turn_start", function(ctx)
            \\  busy_compact = ctx.compact()
            \\end)
            \\jig.on("turn_end", function(ctx)
            \\  if ctx.agent and not ctx.agent.parent then
            \\    ctx.after(10, function(tctx)
            \\      idle_compact = tctx.compact({ instructions = "keep widget names" })
            \\    end)
            \\  end
            \\end)
        );
        const made = t.builder.registry();

        var script: provider_testing.Scripted = .init(io, &.{
            .{ .text = &.{"first reply"}, .usage = .{ .input = 80, .output = 20 } },
            .{ .text = &.{"summary keeping widget names"}, .usage = .{ .input = 40, .output = 10 } },
        });
        defer script.deinit();
        var log: protocol_testing.EventLog(protocol.Message) = .{ .io = io, .skip = protocol_testing.isState };
        defer log.deinit();
        const model: models.Entry = .{
            .name = "model",
            .id = "provider/model",
            .provider = "fake",
            .context_window = 1000,
            .max_output = 0,
        };
        const sid = "20260102T030405-deadbeef";
        const core = try Core.init(testing.allocator, io, .{
            .environ = .empty,
            .providers = &.{.{ .name = "fake", .provider = script.asProvider() }},
            .base_prompt = "system",
            .registry = &made,
            .models = (&model)[0..1],
            .model = 0,
            .cwd = t.dir.root,
            .session_id = sid,
            .compaction = .{ .auto = false, .reserve = 200, .keep_recent = 1 },
        });
        defer core.deinit();
        defer {
            t.host.sink = null;
            t.host.core = .{};
        }
        t.host.sink = core.notifier();
        t.host.core = .from(core);
        try core.start();
        defer core.stop();
        defer _ = t.host.stopBackground(null);
        const link = try core.connect(log.deliveries(), null);
        defer link.close();

        try testing.expect(link.requests().send(.{ .id = 0, .method = .{ .attach = .{
            .version = protocol.version,
        } } }));
        try testing.expect(
            link.requests().send(.{ .id = 1, .method = .{ .subscribe = .{
                .agent = try testing.allocator.dupe(u8, sid),
            } } }),
        );
        try testing.expect(link.requests().send(.{
            .id = 2,
            .method = .{ .prompt_send = .{
                .agent = try testing.allocator.dupe(u8, sid),
                .text = try testing.allocator.dupe(u8, "hello widget"),
            } },
        }));
        try log.waitForRunEnds(1);

        timer_clock.store(1_000_000_000 + 20 * std.time.ns_per_s, .release);
        t.host.lua_actor.wake();
        try log.waitFor(.compaction, 1);

        try t.loadClean("assert(busy_compact == false and idle_compact == true)");
        const compact_req = script.requests.items[1];
        const last_msg = compact_req.messages[compact_req.messages.len - 1].user.text;
        try testing.expect(std.mem.find(u8, last_msg, "keep widget names") != null);
    }
}

test "examples/hooks/idle-compact.lua compacts each agent after idle delay, cancels on prompt, skips small runs" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        {
            var t: TestHost = undefined;
            try t.init(io, .{});
            defer t.deinit();
            try t.host.setModuleDirs(&.{"examples"});

            var timer_clock: std.atomic.Value(i64) = .init(1_000_000_000);
            t.host.setTimerClock(&timer_clock);

            try t.loadClean(
                \\local idle = require("hooks.idle-compact")
                \\assert(idle.delay == 1800 and idle.threshold == 0.5)
                \\idle.instructions = "preserve filenames"
            );
            const made = t.builder.registry();

            var script: provider_testing.Scripted = .init(io, &.{
                .{ .text = &.{"first reply"}, .usage = .{ .input = 500, .output = 100 } },
                .{ .text = &.{"second reply"}, .usage = .{ .input = 550, .output = 100 } },
                .{ .text = &.{"compacted summary"}, .usage = .{ .input = 100, .output = 20 } },
            });
            defer script.deinit();
            var log: protocol_testing.EventLog(protocol.Message) = .{ .io = io, .skip = protocol_testing.isState };
            defer log.deinit();
            const model: models.Entry = .{
                .name = "model",
                .id = "provider/model",
                .provider = "fake",
                .context_window = 1000,
                .max_output = 0,
            };
            const sid = "20260102T030405-deadbeef";
            const core = try Core.init(testing.allocator, io, .{
                .environ = .empty,
                .providers = &.{.{ .name = "fake", .provider = script.asProvider() }},
                .base_prompt = "system",
                .registry = &made,
                .models = (&model)[0..1],
                .model = 0,
                .cwd = t.dir.root,
                .session_id = sid,
                .compaction = .{ .auto = false, .reserve = 100, .keep_recent = 1 },
            });
            defer core.deinit();
            defer {
                t.host.sink = null;
                t.host.core = .{};
            }
            t.host.sink = core.notifier();
            t.host.core = .from(core);
            try core.start();
            defer core.stop();
            defer _ = t.host.stopBackground(null);
            const link = try core.connect(log.deliveries(), null);
            defer link.close();

            try testing.expect(link.requests().send(.{ .id = 0, .method = .{ .attach = .{
                .version = protocol.version,
            } } }));
            try testing.expect(
                link.requests().send(.{ .id = 1, .method = .{ .subscribe = .{
                    .agent = try testing.allocator.dupe(u8, sid),
                } } }),
            );
            try testing.expect(link.requests().send(.{
                .id = 2,
                .method = .{ .prompt_send = .{
                    .agent = try testing.allocator.dupe(u8, sid),
                    .text = try testing.allocator.dupe(u8, "first prompt"),
                } },
            }));
            try log.waitForRunEnds(1);

            timer_clock.store(1_000_000_000 + 1000 * std.time.ns_per_s, .release);
            t.host.lua_actor.wake();
            try testing.expect(link.requests().send(.{
                .id = 3,
                .method = .{ .prompt_send = .{
                    .agent = try testing.allocator.dupe(u8, sid),
                    .text = try testing.allocator.dupe(u8, "second prompt"),
                } },
            }));
            try log.waitForRunEnds(2);

            timer_clock.store(1_000_000_000 + 2000 * std.time.ns_per_s, .release);
            t.host.lua_actor.wake();
            try t.loadClean("return true");
            try testing.expectEqual(@as(usize, 0), log.count(.compaction));

            timer_clock.store(1_000_000_000 + 2800 * std.time.ns_per_s, .release);
            t.host.lua_actor.wake();
            try log.waitFor(.compaction, 1);
            const compact_req = script.requests.items[2];
            const last_msg = compact_req.messages[compact_req.messages.len - 1].user.text;
            try testing.expect(std.mem.find(u8, last_msg, "preserve filenames") != null);
        }

        {
            var t: TestHost = undefined;
            try t.init(io, .{});
            defer t.deinit();
            try t.host.setModuleDirs(&.{"examples"});

            var timer_clock: std.atomic.Value(i64) = .init(1_000_000_000);
            t.host.setTimerClock(&timer_clock);

            const FakeCore = struct {
                io: Io,
                compacts: usize = 0,
                compacted: [16]u8 = undefined,
                compacted_len: usize = 0,
                done: Io.Event = .unset,
                tokens: u64 = 200,
                def: agents.Definition = .{ .name = "default", .description = "root" },

                const Self = @This();

                fn fillUsage(
                    ctx: *anyopaque,
                    _: Allocator,
                    _: ?[]const u8,
                    status: *ui_status.Status,
                    agent_only: bool,
                ) Allocator.Error!bool {
                    const self: *Self = @ptrCast(@alignCast(ctx));
                    _ = agent_only;
                    status.context = .{ .tokens = self.tokens, .window = 1000 };
                    return true;
                }

                fn metadata(ctx: *anyopaque, arena: Allocator, id: []const u8) Allocator.Error!?tools.Context.Metadata {
                    const self: *Self = @ptrCast(@alignCast(ctx));
                    return .{
                        .session = try arena.dupe(u8, "root"),
                        .cwd = try arena.dupe(u8, "/work"),
                        .agent = &self.def,
                        .agent_id = try arena.dupe(u8, id),
                    };
                }

                fn compact(ctx: *anyopaque, agent: []const u8, _: []const u8) bool {
                    const self: *Self = @ptrCast(@alignCast(ctx));
                    self.compacts += 1;
                    self.compacted_len = @min(agent.len, self.compacted.len);
                    @memcpy(self.compacted[0..self.compacted_len], agent[0..self.compacted_len]);
                    self.done.set(self.io);
                    return true;
                }
            };
            var fake: FakeCore = .{ .io = io };
            t.host.core = .{
                .ctx = &fake,
                .fill_usage = FakeCore.fillUsage,
                .agent_metadata = FakeCore.metadata,
                .compact = FakeCore.compact,
            };

            try t.loadClean("require('hooks.idle-compact')");
            const made = t.builder.registry();

            made.turnEnd(.{ .session = "root", .cwd = "/work", .agent = &fake.def, .agent_id = "root" }, t.host.sink);
            fake.tokens = 900;
            made.turnEnd(.{
                .session = "root",
                .cwd = "/work",
                .agent = &fake.def,
                .agent_id = "root/1",
                .parent = "root",
            }, t.host.sink);

            timer_clock.store(1_000_000_000 + 3600 * std.time.ns_per_s, .release);
            t.host.lua_actor.wake();
            try t.loadClean("return true");
            const timeout: Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(10), .clock = .awake } };
            const deadline = timeout.toDeadline(io);
            while (!fake.done.isSet()) {
                fake.done.waitTimeout(io, deadline) catch |err| switch (err) {
                    error.Timeout => if (deadline.toDurationFromNow(io)) |left| {
                        if (left.raw.nanoseconds <= 0) return error.Timeout;
                    },
                    error.Canceled => unreachable,
                };
            }
            try testing.expectEqual(@as(usize, 1), fake.compacts);
            try testing.expectEqualStrings("root/1", fake.compacted[0..fake.compacted_len]);
        }
    }
}

test "tool ctx.progress reports live progress, rejects calls after return, and renderprogress inherits via extends" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();

        try t.loadClean(
            \\local leaked_progress
            \\jig.tool({
            \\  name = "stepper",
            \\  description = "reports progress",
            \\  parameters = { type = "object", properties = {} },
            \\  advance = function(ctx)
            \\    leaked_progress = ctx.progress
            \\    ctx.progress("step 1")
            \\    ctx.progress(nil)
            \\    return "ok"
            \\  end,
            \\  renderprogress = function(_, info)
            \\    return {
            \\      { "[" .. info.progress .. "] ", { role = "accent" } },
            \\      { info.summary, { role = "muted" } },
            \\    }
            \\  end,
            \\})
            \\jig.tool({
            \\  name = "stepper_child",
            \\  extends = "stepper",
            \\})
            \\jig.tool({
            \\  name = "probe_leaked",
            \\  description = "calls leaked progress and renderprogress helper",
            \\  parameters = { type = "object", properties = {} },
            \\  advance = function(ctx)
            \\    local ok, err = pcall(leaked_progress, "late")
            \\    assert(not ok and tostring(err):find("no longer running"), tostring(err))
            \\    local spans = ctx.tools.stepper_child.renderprogress({ summary = "job", progress = "2/3" })
            \\    assert(type(spans) == "table" and #spans == 2)
            \\    return spans[1][1] .. spans[2][1]
            \\  end,
            \\})
        );

        const reg = t.builder.registry();
        try testing.expect(reg.hasRenderProgress("stepper"));
        try testing.expect(reg.hasRenderProgress("stepper_child"));
        try testing.expect(!reg.hasRenderProgress("probe_leaked"));

        const Recorder = struct {
            events: std.ArrayList([]u8) = .empty,
            gpa: Allocator,

            const Self = @This();

            fn deinit(self: *Self) void {
                for (self.events.items) |item| self.gpa.free(item);
                self.events.deinit(self.gpa);
                self.* = undefined;
            }

            fn set(raw: *anyopaque, call_id: []const u8, tool_name: []const u8, _: []const u8, text: []const u8) void {
                const self: *Self = @ptrCast(@alignCast(raw));
                const line = self.gpa.print("{s}:{s}:{s}", .{ call_id, tool_name, text }) catch return;
                self.events.append(self.gpa, line) catch self.gpa.free(line);
            }
        };

        var recorder: Recorder = .{ .gpa = testing.allocator };
        defer recorder.deinit();

        var ctx = t.dir.context();
        ctx.runtime.?.tools = .{ .registry = &reg };
        ctx.call.call_id = "call-1";
        ctx.call.progress = .{ .ctx = &recorder, .set = Recorder.set };

        const res = reg.call(ctx, t.dir.arena(), "stepper", "{}");
        try testing.expect(!res.is_error);
        try testing.expectEqualStrings("ok", res.text);
        try testing.expectEqual(@as(usize, 2), recorder.events.items.len);
        try testing.expectEqualStrings("call-1:stepper:step 1", recorder.events.items[0]);
        try testing.expectEqualStrings("call-1:stepper:", recorder.events.items[1]);

        const render_ctx: tools.RenderContext = .{
            .cwd = ctx.env.metadata.cwd orelse "",
            .tools = .{ .registry = &reg },
        };
        const shown = (try reg.renderProgress(t.dir.arena(), render_ctx, "stepper_child", .{
            .summary = "work",
            .progress = "halfway",
        })).?;
        try testing.expectEqual(@as(usize, 2), shown.len);
        try testing.expectEqualStrings("[halfway] ", shown[0].text);
        try testing.expectEqual(tools.content.Role.accent, shown[0].style.role);
        try testing.expectEqualStrings("work", shown[1].text);

        const probe = reg.call(ctx, t.dir.arena(), "probe_leaked", "{}");
        try testing.expect(!probe.is_error);
        try testing.expectEqualStrings("[2/3] job", probe.text);
    }
}

test "ctx.spawn, ctx.wait (yielding), ctx.stop, and agentless ctx.post work and validate options" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();

        const StateBox = struct {
            io: Io,
            gate: Io.Event = .unset,
            waiting: Io.Event = .unset,
            spawn_calls: usize = 0,
            /// Spawned agents that were not released.
            held: std.atomic.Value(u32) = .init(0),
            stop_calls: usize = 0,
            last_stop_target: [32]u8 = undefined,
            last_stop_target_len: usize = 0,
            last_send_agentless: bool = false,
            last_wake: ?bool = null,
            last_to_empty: bool = false,
            def: agents.Definition = .{ .name = "default", .description = "root" },

            const Self = @This();

            fn spawn(
                raw: *anyopaque,
                arena: Allocator,
                from: ?[]const u8,
                request: Core.SpawnRequest,
            ) Core.SpawnResult {
                const self: *Self = @ptrCast(@alignCast(raw));
                if (from == null) return .{ .err = "not spawned: no agent" };
                if (!std.mem.eql(u8, request.title, "task")) return .{ .err = "bad title" };
                if (request.agent) |n| if (!std.mem.eql(u8, n, "scout")) return .{ .err = "bad agent" };
                if (!std.mem.eql(u8, request.prompt, "go")) return .{ .err = "bad prompt" };
                if (request.cwd) |dir| if (!std.mem.eql(u8, dir, "../other")) return .{ .err = "bad cwd" };
                for (request.vars) |item| {
                    if (!std.mem.eql(u8, item.name, "triage")) return .{ .err = "bad var name" };
                    if (!std.mem.eql(u8, item.json, "{\"event\":7}")) return .{ .err = "bad var value" };
                }
                if (request.model) |model| {
                    if (!std.mem.eql(u8, model, "fake/small")) return .{ .err = "bad model" };
                    if (request.thinking != .low) return .{ .err = "bad thinking" };
                    if (!std.meta.eql(request.limits, .{ .steps = 8, .time = 1.5 })) return .{ .err = "bad limits" };
                }
                if (request.ephemeral != request.hidden) return .{ .err = "bad flags" };
                self.spawn_calls += 1;
                _ = self.held.fetchAdd(1, .monotonic);
                const num: u32 = @intCast(self.spawn_calls);
                const id = arena.print("s/{d}", .{num}) catch "s/1";
                return .{ .ok = .{ .agent = id } };
            }

            fn release(raw: *anyopaque, _: []const u8) void {
                const self: *Self = @ptrCast(@alignCast(raw));
                _ = self.held.fetchSub(1, .monotonic);
            }

            fn send(
                raw: *anyopaque,
                arena: Allocator,
                from: ?[]const u8,
                to: []const []const u8,
                payload: *const Core.Sending.Payload,
                _: bool,
            ) tools.Result {
                const self: *Self = @ptrCast(@alignCast(raw));
                self.last_send_agentless = (from == null);
                self.last_to_empty = (to.len == 0);
                self.last_wake = payload.wake;
                return tools.plainResult(arena, "sent as user", false);
            }

            fn wait(
                raw: *anyopaque,
                arena: Allocator,
                _: ?[]const u8,
                target: []const u8,
                _: *const Latch,
                _: ?*const Latch,
            ) Core.WaitResult {
                const self: *Self = @ptrCast(@alignCast(raw));
                self.waiting.set(self.io);
                self.gate.waitUncancelable(self.io);
                const text = arena.print("partial {s}", .{target}) catch "partial";
                return .{ .ended = .{ .end = .{ .limit = .time }, .text = text, .problem = "too slow" } };
            }

            fn stop(raw: *anyopaque, arena: Allocator, _: ?[]const u8, target: []const u8) tools.Result {
                const self: *Self = @ptrCast(@alignCast(raw));
                self.stop_calls += 1;
                const n = @min(target.len, self.last_stop_target.len);
                @memcpy(self.last_stop_target[0..n], target[0..n]);
                self.last_stop_target_len = n;
                return tools.plainResult(arena, "stopped", false);
            }
        };

        var box: StateBox = .{ .io = io };
        t.host.core = .{
            .ctx = &box,
            .spawn = StateBox.spawn,
            .release = StateBox.release,
            .send = StateBox.send,
            .wait = StateBox.wait,
            .stop = StateBox.stop,
        };

        try t.loadClean(
            \\jig.on("ui_attach", function(ctx)
            \\  assert(ctx.post({ text = "hi", delivery = "interrupt" }) == true)
            \\  ctx.post({ name = "watch.changed", text = "changed", delivery = "interrupt" })
            \\  ctx.post({ name = "watch.changed", text = "changed", delivery = "defer" })
            \\  assert(not pcall(ctx.post, { data = 1, delivery = "queue" }))
            \\  assert(not pcall(ctx.post, { text = "hi", delivery = "bogus" }))
            \\  assert(ctx.stop({ agent = "s/2" }) == "stopped")
            \\  local n, err = ctx.spawn({ title = "task", prompt = "go" })
            \\  assert(n == nil and err == "not spawned: no agent")
            \\  local s, serr = ctx.stop()
            \\  assert(s == nil and serr == "not stopped: no agent")
            \\  local i, ierr = ctx.interrupt()
            \\  assert(i == nil and ierr == "not interrupted: no agent")
            \\  local co = coroutine.create(function() return ctx.wait("s") end)
            \\  local ok, werr = coroutine.resume(co)
            \\  assert(not ok and werr:find("cannot wait here", 1, true), tostring(werr))
            \\end)
            \\jig.tool({
            \\  name = "waiter",
            \\  advance = function(ctx)
            \\    local s1 = assert(ctx.spawn({ title = "task", prompt = "go" }))
            \\    assert(s1.number == nil and s1.agent == "s/1" and s1.job == nil)
            \\    local s2 = assert(ctx.spawn({ title = "task", agent = "scout", prompt = "go", cwd = "../other",
            \\      vars = { triage = { event = 7 }, skip = jig.json.null }, model = "fake/small", thinking = "low",
            \\      limits = { steps = 8, time = 1.5 } }))
            \\    assert(s2.number == nil and s2.agent == "s/2" and s2.job == nil)
            \\    ctx.post({ text = "self prompt", delivery = "interrupt" })
            \\    assert(not pcall(ctx.spawn, "bad"))
            \\    assert(not pcall(ctx.spawn, { title = "", prompt = "go" }))
            \\    assert(not pcall(ctx.spawn, { title = "task" }))
            \\    assert(not pcall(ctx.spawn, { title = "task", prompt = "" }))
            \\    assert(not pcall(ctx.spawn, { title = "task", prompt = "go", agent = "" }))
            \\    assert(not pcall(ctx.spawn, { title = "task", prompt = "go", cwd = "" }))
            \\    assert(not pcall(ctx.spawn, { title = "task", prompt = "go", cwd = 42 }))
            \\    assert(not pcall(ctx.spawn, { title = "task", prompt = "go", vars = { "x" } }))
            \\    assert(not pcall(ctx.spawn, { title = "task", prompt = "go", vars = { f = print } }))
            \\    assert(not pcall(ctx.spawn, { title = "task", prompt = "go", bogus = 1 }))
            \\    assert(not pcall(ctx.spawn, { title = "task", prompt = "go", hidden = 1 }))
            \\    assert(ctx.spawn({ title = "task", prompt = "go", ephemeral = true, hidden = true }))
            \\    assert(not pcall(ctx.spawn, { title = "task", prompt = "go", thinking = "lots" }))
            \\    for _, limits in ipairs({ 3, { steps = 0 }, { time = 0 }, { time = -1 }, { tokens = 1 } }) do
            \\      assert(not pcall(ctx.spawn, { title = "task", prompt = "go", limits = limits }))
            \\    end
            \\    assert(not pcall(ctx.post, { name = "bad", text = "x" }))
            \\    assert(not pcall(ctx.wait, 1))
            \\    assert(not pcall(ctx.wait, ""))
            \\    assert(not pcall(ctx.stop, 42))
            \\    assert(not pcall(ctx.stop, { agent = 1 }))
            \\    assert(not pcall(ctx.stop, { agent = "" }))
            \\    local ended = assert(ctx.wait("s/2"))
            \\    return table.concat({ ended.reason, ended.limit, ended.text, ended.error }, "|")
            \\  end,
            \\})
            \\jig.tool({
            \\  name = "ping",
            \\  advance = function() return "pong" end,
            \\})
        );

        _ = try t.uiOptions();
        try testing.expect(box.last_send_agentless);
        try testing.expect(box.last_to_empty);
        try testing.expectEqual(false, box.last_wake.?);
        try testing.expectEqualStrings("s/2", box.last_stop_target[0..box.last_stop_target_len]);

        const made = t.builder.registry();
        const Run = struct {
            fn callWait(reg: *const registry.Registry, ctx: tools.Context, state: *StateBox, out: *[]const u8) void {
                defer state.waiting.set(state.io);
                var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
                defer arena_state.deinit();
                const res = reg.call(ctx, arena_state.allocator(), "waiter", "{}");
                out.* = testing.allocator.dupe(u8, res.text) catch "";
            }
        };
        var wait_ctx = t.dir.context();
        wait_ctx.env.metadata = .{ .agent_id = "s", .agent = &box.def };
        var out: []const u8 = "";
        defer testing.allocator.free(out);
        var task = try io.concurrent(Run.callWait, .{ &made, wait_ctx, &box, &out });
        var joined = false;
        defer if (!joined) {
            box.gate.set(io);
            task.await(io);
        };

        try box.waiting.wait(io);
        try testing.expectEqual(3, box.held.load(.monotonic));
        const ping = made.call(t.dir.context(), t.dir.arena(), "ping", "{}");
        try testing.expect(!ping.is_error);
        try testing.expectEqualStrings("pong", ping.text);

        box.gate.set(io);
        task.await(io);
        joined = true;
        try testing.expectEqual(0, box.held.load(.monotonic));
        try testing.expectEqualStrings("limit|time|partial s/2|too slow", out);
    }
}

test "Lua tool composing ctx.spawn and ctx.wait matches agent__spawn" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        const Mode = enum { compose_spawn, agent_start };
        const Runner = struct {
            fn run(mode: Mode, arena: Allocator, fn_io: Io) ![]const u8 {
                var t: TestHost = undefined;
                try t.init(fn_io, .{});
                defer t.deinit();

                try t.loadClean(
                    \\child_hooks = 0
                    \\jig.on("turn_start", function(ctx)
                    \\  if ctx.agent and ctx.agent.parent then child_hooks = child_hooks + 1 end
                    \\end)
                    \\jig.tool({
                    \\  name = "compose_spawn",
                    \\  advance = function(ctx)
                    \\    local child = assert(ctx.spawn({ title = "work", prompt = "do it" }))
                    \\    assert(child.number == nil and child.agent == "s/1" and child.job == nil)
                    \\    return assert(ctx.wait(child.agent)).text
                    \\  end,
                    \\})
                );

                var jobs: tools.Jobs = .init(testing.allocator, fn_io);
                defer jobs.deinit();
                try t.builder.register(tools.agent.spawn_tool);
                try t.builder.register(tools.agent.message_tool);
                try t.builder.register(tools.agent.interrupt_tool);
                const made = t.builder.registry();

                const tc = struct {
                    fn call(id: []const u8, name: []const u8, args: []const u8) provider.ToolCall {
                        return .{ .id = id, .name = name, .args_json = args };
                    }
                }.call;

                const steps: []const provider_testing.Scripted.Step = switch (mode) {
                    .compose_spawn => &.{
                        .{ .calls = &.{tc("c1", "compose_spawn", "{}")}, .finish = .tool_calls, .prompt = "go" },
                        .{ .text = &.{"child answer"}, .prompt = "do it" },
                        .{ .text = &.{"done"}, .prompt = "go" },
                        .{ .text = &.{"noted"}, .prompt = "child answer" },
                    },
                    .agent_start => &.{
                        .{
                            .calls = &.{tc("c1", "agent__spawn", "{\"title\":\"work\",\"prompt\":\"do it\"}")},
                            .finish = .tool_calls,
                            .prompt = "go",
                        },
                        .{ .text = &.{"waiting"}, .prompt = "go" },
                        .{ .text = &.{"child answer"}, .prompt = "do it" },
                        .{ .text = &.{"done"}, .prompt = "go" },
                    },
                };

                var script: provider_testing.Scripted = .init(fn_io, steps);
                defer script.deinit();
                var log: protocol_testing.EventLog(protocol.Message) = .{
                    .io = fn_io,
                    .skip = protocol_testing.isActionState,
                };
                defer log.deinit();
                const model: models.Entry = .{
                    .name = "model",
                    .id = "provider/model",
                    .provider = "fake",
                    .context_window = 100_000,
                    .max_output = 0,
                };
                const core = try Core.init(testing.allocator, fn_io, .{
                    .environ = .empty,
                    .providers = &.{.{ .name = "fake", .provider = script.asProvider() }},
                    .base_prompt = "system",
                    .registry = &made,
                    .jobs = &jobs,
                    .models = (&model)[0..1],
                    .model = 0,
                    .cwd = t.dir.root,
                    .session_id = "s",
                });
                defer core.deinit();
                defer {
                    t.host.sink = null;
                    t.host.core = .{};
                }
                t.host.sink = core.notifier();
                t.host.core = .from(core);
                try core.start();
                defer core.stop();
                const link = try core.connect(log.deliveries(), null);
                defer link.close();
                try testing.expect(link.requests().send(.{ .id = 0, .method = .{ .attach = .{
                    .version = protocol.version,
                } } }));
                try testing.expect(link.requests().send(.{
                    .id = 1,
                    .method = .{ .subscribe = .{ .agent = try testing.allocator.dupe(u8, "s") } },
                }));
                try log.waitFor(.response, 2);

                try testing.expect(link.requests().send(.{
                    .id = 2,
                    .method = .{ .prompt_send = .{
                        .agent = try testing.allocator.dupe(u8, "s"),
                        .text = try testing.allocator.dupe(u8, "go"),
                    } },
                }));
                const final_step: usize = if (mode == .agent_start) 3 else 2;
                try script.waitForStep(final_step);
                try t.loadClean("assert(child_hooks == 1)");
                const msgs = script.answered(final_step).?.messages;
                if (mode == .agent_start) {
                    for (msgs) |msg| {
                        if (msg == .post and std.mem.eql(u8, msg.post.name, "job_end")) {
                            return arena.dupe(u8, msg.post.text);
                        }
                    }
                    return error.MissingJobEvent;
                }
                for (msgs) |msg| {
                    if (msg == .tool_result and std.mem.eql(u8, msg.tool_result.call_id, "c1")) {
                        return arena.dupe(u8, msg.tool_result.text);
                    }
                }
                return error.MissingToolResult;
            }
        };

        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        const via_spawn = try Runner.run(.compose_spawn, arena, io);
        const via_agent = try Runner.run(.agent_start, arena, io);
        try testing.expectEqualStrings("child answer", via_spawn);
        try testing.expectStringEndsWith(via_agent, "\n\n" ++ "agent s/1 finished\n\nchild answer");
    }
}

test "Lua ctx permissions table, self-wait refusal, a hook's message, action stop, and depth limit" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();

        try t.loadClean(
            \\hook_send_result = nil
            \\action_stop_result = nil
            \\user_perms_ok = false
            \\jig.on("turn_end", function(ctx)
            \\  if _G.fire_hook and ctx.agent and ctx.agent.id == "s" and hook_send_result == nil then
            \\    assert(pcall(ctx.post, { to = "s/1", text = "from hook" }))
            \\    hook_send_result = "sent to agent s/1"
            \\  end
            \\end)
            \\jig.on("ui_attach", function(ctx)
            \\  -- User ctx (no agent) may wait, interrupt, and stop any agent.
            \\  if _G.check_user_perms then
            \\    local w0 = assert(ctx.wait("s"))
            \\    local w1 = assert(ctx.wait("s/1"))
            \\    local w3 = assert(ctx.wait("s/3"))
            \\    assert(w0.reason and w1.reason and w3.reason)
            \\    local ok, werr = pcall(table.sort, { 2, 1 }, function() ctx.wait("s") return false end)
            \\    assert(not ok and werr:find("cannot wait here", 1, true), tostring(werr))
            \\    assert(ctx.interrupt({ agent = "s" }) == "agent s has no turn")
            \\    assert(ctx.interrupt({ agent = "s/1" }) == "agent s/1 has no turn")
            \\    assert(ctx.interrupt({ agent = "s/3" }) == "agent s/3 has no turn")
            \\    assert(ctx.stop({ agent = "s/3" }) ~= nil)
            \\    user_perms_ok = true
            \\  end
            \\end)
            \\jig.action({
            \\  name = "demo.stop_two",
            \\  label = "Stop two",
            \\  execute = function(ctx)
            \\    action_stop_result = assert(ctx.stop({ agent = "s/2" }))
            \\  end,
            \\})
            \\jig.tool({
            \\  name = "check_perms",
            \\  advance = function(ctx)
            \\    if ctx.agent.id == "s" then
            \\      -- Root (s): self wait fails; child (s/1) & grandchild (s/3) allowed; self interrupt allowed.
            \\      local wself, werr = ctx.wait("s")
            \\      assert(wself == nil and werr == "an agent cannot wait on itself")
            \\      assert(ctx.wait("s/2") ~= nil)
            \\      assert(ctx.wait("s/3") ~= nil)
            \\      assert(ctx.interrupt({ agent = "s/2" }) == "agent s/2 has no turn")
            \\      assert(ctx.stop({ agent = "s/2" }) ~= nil)
            \\      assert(ctx.stop({ agent = "s/3" }) ~= nil)
            \\      return "root-ok"
            \\    else
            \\      -- Child s/1 (depth 1): self wait fails; parent (s) & sibling (s/2) refused.
            \\      local wself, werr = ctx.wait("s/1")
            \\      assert(wself == nil and werr == "an agent cannot wait on itself")
            \\      for _, bad in ipairs({ "s", "s/2" }) do
            \\        local want = "not allowed: agent " .. bad .. " is not below agent s/1"
            \\        local a, ae = ctx.wait(bad)
            \\        assert(a == nil and ae == want, tostring(ae))
            \\        local b, be = ctx.interrupt({ agent = bad })
            \\        assert(b == nil and be == want, tostring(be))
            \\        local c, ce = ctx.stop({ agent = bad })
            \\        assert(c == nil and ce == want, tostring(ce))
            \\        local ok, de = ctx.post({ to = bad, text = "hi", delivery = "interrupt" })
            \\        assert(ok == nil and de:find(want, 1, true), tostring(de))
            \\      end
            \\      -- Grandchild s/3 is below s/1: wait/interrupt/stop allowed.
            \\      assert(ctx.wait("s/3").text == "g3 ready")
            \\      assert(ctx.interrupt({ agent = "s/3" }) == "agent s/3 has no turn")
            \\      assert(ctx.stop({ agent = "s/3" }) ~= nil)
            \\      -- Depth limit 2: spawning from depth 1 succeeds (agent s/4 at depth 2).
            \\      local s4 = assert(ctx.spawn({ title = "leaf", prompt = "init-4" }))
            \\      assert(s4.number == nil and s4.agent == "s/4" and s4.job == nil)
            \\      assert(ctx.wait("s/4").text == "leaf ready")
            \\      return "child-ok"
            \\    end
            \\  end,
            \\})
            \\jig.tool({
            \\  name = "try_spawn_deep",
            \\  advance = function(ctx)
            \\    local n, err = ctx.spawn({ title = "too deep", prompt = "nope" })
            \\    assert(n == nil and err:find("depth", 1, true), tostring(err))
            \\    return "depth-ok"
            \\  end,
            \\})
        );

        var jobs: tools.Jobs = .init(testing.allocator, io);
        defer jobs.deinit();
        const made = t.builder.registry();

        const tc = struct {
            fn call(id: []const u8, name: []const u8, args: []const u8) provider.ToolCall {
                return .{ .id = id, .name = name, .args_json = args };
            }
        }.call;

        var script: provider_testing.Scripted = .init(io, &.{
            .{ .text = &.{"c1 ready"}, .prompt = "init-1" },
            .{ .text = &.{"c2 ready"}, .prompt = "init-2" },
            .{ .text = &.{"g3 ready"}, .prompt = "init-3" },
            .{ .calls = &.{tc("p0", "check_perms", "{}")}, .finish = .tool_calls, .prompt = "check-root" },
            .{ .text = &.{"root-done"}, .prompt = "check-root" },
            .{ .text = &.{"hook-reply"}, .prompt = "init-1" },
            .{ .calls = &.{tc("p1", "check_perms", "{}")}, .finish = .tool_calls, .prompt = "init-1" },
            .{ .text = &.{"leaf ready"}, .prompt = "init-4" },
            .{ .text = &.{"child-done"}, .prompt = "init-1" },
            .{ .calls = &.{tc("p3", "try_spawn_deep", "{}")}, .finish = .tool_calls, .prompt = "init-3" },
            .{ .text = &.{"depth-done"}, .prompt = "init-3" },
            .{ .text = &.{"working"}, .wait_for_abort = true, .prompt = "init-2" },
        });
        defer script.deinit();

        var log: protocol_testing.EventLog(protocol.Message) = .{ .io = io, .skip = protocol_testing.isActionState };
        defer log.deinit();
        const model: models.Entry = .{
            .name = "model",
            .id = "provider/model",
            .provider = "fake",
            .context_window = 100_000,
            .max_output = 0,
        };
        const core = try Core.init(testing.allocator, io, .{
            .environ = .empty,
            .providers = &.{.{ .name = "fake", .provider = script.asProvider() }},
            .base_prompt = "system",
            .registry = &made,
            .jobs = &jobs,
            .caller = t.host.caller(),
            .models = (&model)[0..1],
            .model = 0,
            .cwd = t.dir.root,
            .session_id = "s",
            .limits = .{ .depth = 2 },
        });
        defer core.deinit();
        defer {
            t.host.sink = null;
            t.host.core = .{};
        }
        t.host.sink = core.notifier();
        t.host.core = .from(core);
        try core.start();
        defer core.stop();
        const link = try core.connect(log.deliveries(), null);
        defer link.close();
        try testing.expect(link.requests().send(.{ .id = 0, .method = .{ .attach = .{
            .version = protocol.version,
        } } }));
        try testing.expect(link.requests().send(.{
            .id = 1,
            .method = .{ .subscribe = .{ .agent = try testing.allocator.dupe(u8, "s") } },
        }));
        try log.waitFor(.response, 2);

        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var wait_abort: Latch = .{};
        try testing.expectEqualStrings("s/1", core.spawnFrom(arena, "s", .{
            .title = "c1",
            .prompt = "init-1",
        }).ok.agent);
        try script.waitForCount(1);
        _ = core.waitFrom(arena, null, "s/1", &wait_abort);
        _ = core.waitFrom(arena, null, "s", &wait_abort);
        try testing.expectEqualStrings("s/2", core.spawnFrom(arena, "s", .{
            .title = "c2",
            .prompt = "init-2",
        }).ok.agent);
        try script.waitForCount(2);
        _ = core.waitFrom(arena, null, "s/2", &wait_abort);
        _ = core.waitFrom(arena, null, "s", &wait_abort);
        try testing.expectEqualStrings("s/3", core.spawnFrom(arena, "s/1", .{
            .title = "g3",
            .prompt = "init-3",
        }).ok.agent);
        try script.waitForCount(3);
        _ = core.waitFrom(arena, null, "s/3", &wait_abort);
        _ = core.waitFrom(arena, null, "s/1", &wait_abort);
        _ = core.waitFrom(arena, null, "s", &wait_abort);

        try t.loadClean("fire_hook = true");
        try testing.expect(link.requests().send(.{
            .id = 10,
            .method = .{ .prompt_send = .{
                .agent = try testing.allocator.dupe(u8, "s"),
                .text = try testing.allocator.dupe(u8, "check-root"),
            } },
        }));
        try script.waitForCount(6);
        _ = core.waitFrom(arena, null, "s", &wait_abort);
        _ = core.waitFrom(arena, null, "s/1", &wait_abort);
        try t.loadClean("assert(hook_send_result == 'sent to agent s/1', tostring(hook_send_result))");

        try testing.expect(link.requests().send(.{
            .id = 11,
            .method = .{ .subscribe = .{ .agent = try testing.allocator.dupe(u8, "s/1") } },
        }));
        try testing.expect(link.requests().send(.{
            .id = 12,
            .method = .{ .subscribe = .{ .agent = try testing.allocator.dupe(u8, "s/2") } },
        }));
        try testing.expect(link.requests().send(.{
            .id = 13,
            .method = .{ .subscribe = .{ .agent = try testing.allocator.dupe(u8, "s/3") } },
        }));
        try testing.expect(link.requests().send(.{
            .id = 14,
            .method = .{ .prompt_send = .{
                .agent = try testing.allocator.dupe(u8, "s/1"),
                .text = try testing.allocator.dupe(u8, "check-child"),
            } },
        }));
        try script.waitForStep(8);
        const child_msgs = script.answered(8).?.messages;
        var saw_child_ok = false;
        for (child_msgs) |msg| {
            if (msg == .tool_result and std.mem.eql(u8, msg.tool_result.text, "child-ok")) saw_child_ok = true;
        }
        try testing.expect(saw_child_ok);
        _ = core.waitFrom(arena, null, "s/1", &wait_abort);

        try testing.expect(link.requests().send(.{
            .id = 15,
            .method = .{ .prompt_send = .{
                .agent = try testing.allocator.dupe(u8, "s/3"),
                .text = try testing.allocator.dupe(u8, "check-depth"),
            } },
        }));
        try script.waitForStep(10);
        const depth_msgs = script.answered(10).?.messages;
        try testing.expectEqualStrings("depth-ok", depth_msgs[depth_msgs.len - 1].tool_result.text);

        try t.loadClean("check_user_perms = true");
        _ = try t.uiOptions();
        try t.loadClean("assert(user_perms_ok == true)");

        try testing.expect(link.requests().send(.{
            .id = 16,
            .method = .{ .prompt_send = .{
                .agent = try testing.allocator.dupe(u8, "s/2"),
                .text = try testing.allocator.dupe(u8, "hang"),
            } },
        }));
        try log.waitForState("s/2", .running);
        try testing.expect(link.requests().send(.{
            .id = 17,
            .method = .{ .action_run = .{
                .agent = try testing.allocator.dupe(u8, "s"),
                .name = try testing.allocator.dupe(u8, "demo.stop_two"),
            } },
        }));
        try log.waitForState("s/2", .idle);
        try t.loadClean("assert(action_stop_result == 'stopped agent s/2')");
    }
}

test "extension tool calling ctx.tools.job.wait unwinds cleanly on restart yield" {
    var t: TestHost = undefined;
    try t.init(testing.io, .{});
    defer t.deinit();

    try t.loadClean(
        \\after_wait = false
        \\jig.tool({
        \\  name = "ext_waiter",
        \\  description = "waits on a job",
        \\  parameters = { type = "object", properties = {} },
        \\  advance = function(ctx)
        \\    ctx.tools.job.wait.execute({ id = 1, timeout = 30 })
        \\    after_wait = true
        \\    return "done"
        \\  end,
        \\})
    );

    const reg = t.builder.registry();
    var jobs: tools.job.Jobs = .init(testing.allocator, testing.io);
    defer jobs.deinit();

    const Blocker = struct {
        const Self = @This();
        io: Io,
        gate: Io.Event = .unset,

        fn run(_: tools.job.Jobs.Handle, raw: *anyopaque) tools.job.Jobs.Outcome {
            const self: *Self = @ptrCast(@alignCast(raw));
            self.gate.waitUncancelable(self.io);
            return .{ .status = .completed, .text = "ok" };
        }
        fn noop(_: Allocator, _: Io, _: *anyopaque) void {}
    };
    var blocker: Blocker = .{ .io = testing.io };
    const id = try jobs.startTask("a", .{
        .tool = "bash",
        .label = "hold",
        .started = Io.Clock.awake.now(testing.io),
        .state = &blocker,
        .run = Blocker.run,
        .deinit = Blocker.noop,
    });
    try testing.expectEqual(1, id);

    var abort: Latch = .{};
    var restart_latch: Latch = .{};
    var restart_point: tools.Context.RestartPoint = .{ .pending = &restart_latch };
    const Signaler = struct {
        fn run(io: Io, point: *const tools.Context.RestartPoint, latch: *Latch) void {
            var waited: usize = 0;
            while (!point.inSafeWait() and waited < 2000) : (waited += 1) {
                io.sleep(.fromMilliseconds(1), .awake) catch |err| switch (err) {
                    error.Canceled => return,
                };
            }
            latch.set(io);
        }
    };
    var sig = try testing.io.concurrent(Signaler.run, .{ testing.io, &restart_point, &restart_latch });
    defer sig.cancel(testing.io);

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const ext = reg.find("ext_waiter").?;
    const result = ext.execute(ext, .{
        .env = .{
            .io = testing.io,
            .environ = .empty,
            .metadata = .{ .agent_id = "a", .cwd = t.dir.root },
        },
        .call = .{ .abort = &abort, .restart = &restart_point },
        .runtime = .{ .direct_jobs = &jobs, .tools = .{ .registry = &reg } },
    }, arena_state.allocator(), "{}");
    blocker.gate.set(testing.io);

    try testing.expect(!result.is_error);
    try testing.expect(restart_point.didYield());
    var where_buf: [64]u8 = undefined;
    try testing.expectEqualStrings("job__wait", restart_point.where(testing.io, &where_buf));
    try t.loadClean("assert(after_wait == false)");
}

test "jig.notify forwards MIME bundles and styled segments to sink.bundle" {
    var t: TestHost = undefined;
    try t.init(testing.io, .{});
    defer t.deinit();

    const Capture = struct {
        const Self = @This();
        const Entry = struct {
            level: tools.Notify.Level,
            bundle: tools.content.Bundle,
            alert_title: ?[]u8 = null,
            alert_body: ?[]u8 = null,
        };
        gpa: Allocator,
        entries: std.ArrayList(Entry) = .empty,

        fn send(_: *anyopaque, _: tools.Notify.Level, _: []const u8) void {}

        fn sendBundle(
            ctx: *anyopaque,
            level: tools.Notify.Level,
            content_bundle: tools.content.Bundle,
            alert: ?tools.Notify.Alert,
        ) void {
            const self: *Self = @ptrCast(@alignCast(ctx));
            const copy = content_bundle.dupe(self.gpa) catch return;
            const alert_body = if (alert) |a| self.gpa.dupe(u8, a.body) catch {
                copy.deinit(self.gpa);
                return;
            } else null;
            const alert_title = if (alert) |a| if (a.title) |title| self.gpa.dupe(u8, title) catch {
                if (alert_body) |b| self.gpa.free(b);
                copy.deinit(self.gpa);
                return;
            } else null else null;
            self.entries.append(self.gpa, .{
                .level = level,
                .bundle = copy,
                .alert_title = alert_title,
                .alert_body = alert_body,
            }) catch {
                if (alert_title) |title| self.gpa.free(title);
                if (alert_body) |b| self.gpa.free(b);
                copy.deinit(self.gpa);
            };
        }
    };
    var cap: Capture = .{ .gpa = testing.allocator };
    defer {
        for (cap.entries.items) |entry| {
            entry.bundle.deinit(testing.allocator);
            if (entry.alert_title) |title| testing.allocator.free(title);
            if (entry.alert_body) |body| testing.allocator.free(body);
        }
        cap.entries.deinit(testing.allocator);
    }

    t.host.sink = .{ .ctx = &cap, .send = Capture.send, .send_bundle = Capture.sendBundle };
    try t.loadClean(
        \\jig.notify({
        \\  ["text/markdown"] = "Open [Sign in](https://example.com/auth)",
        \\  ["text/plain"] = "Open https://example.com/auth",
        \\}, "info")
        \\jig.notify({ "Status: ", { "ready", { role = "added", bold = true } } }, "info")
        \\jig.notify("Build done", { alert = true })
        \\jig.notify(nil, { level = "warning", alert = { title = "Attention", body = "Please sign in" } })
        \\jig.notify("Ignored empty", { alert = false })
        \\assert(not pcall(jig.notify, nil, { alert = true }))
        \\assert(not pcall(jig.notify, "x", "info", { level = "warning" }))
        \\assert(not pcall(jig.notify, nil, { alert = { body = "" } }))
        \\assert(not pcall(jig.notify, "x", { bogus = true }))
    );
    try testing.expectEqual(@as(usize, 5), cap.entries.items.len);
    try testing.expectEqualStrings(
        "Open [Sign in](https://example.com/auth)",
        cap.entries.items[0].bundle.markdown().?,
    );
    try testing.expectEqualStrings("Open https://example.com/auth", cap.entries.items[0].bundle.plain().?);
    try testing.expectEqual(@as(?[]u8, null), cap.entries.items[0].alert_body);
    const segs = cap.entries.items[1].bundle.segments().?;
    try testing.expectEqualStrings("Status: ready", segs.text);
    try testing.expectEqual(tools.content.Role.added, segs.runs[1].style.role);
    try testing.expectEqualStrings("Build done", cap.entries.items[2].bundle.plain().?);
    try testing.expectEqualStrings("Build done", cap.entries.items[2].alert_body.?);
    try testing.expectEqual(@as(?[]u8, null), cap.entries.items[2].alert_title);
    try testing.expectEqual(tools.Notify.Level.warning, cap.entries.items[3].level);
    try testing.expectEqual(@as(usize, 0), cap.entries.items[3].bundle.entries.len);
    try testing.expectEqualStrings("Attention", cap.entries.items[3].alert_title.?);
    try testing.expectEqualStrings("Please sign in", cap.entries.items[3].alert_body.?);
    try testing.expectEqual(@as(?[]u8, null), cap.entries.items[4].alert_body);
}

const Counting = struct {
    ended: std.atomic.Value(u32) = .init(0),

    fn tool(self: *Counting) tools.Tool {
        return .{
            .name = "count",
            .description = "Passes 1, 2, and so on up to `last`.",
            .parameters_json = "{}",
            .callback = true,
            .execute = count,
            .ctx = self,
        };
    }

    fn count(tool_self: *const tools.Tool, ctx: tools.Context, arena: Allocator, args_json: []const u8) tools.Result {
        const self: *Counting = @ptrCast(@alignCast(tool_self.ctx orelse unreachable));
        defer _ = self.ended.fetchAdd(1, .monotonic);
        if (ctx.call.callback != null and ctx.call.job_id != null) return tools.fail(arena, "the call has a job", .{});
        const args = std.json.parseFromSliceLeaky(struct { last: u32 = 1000 }, arena, args_json, .{}) catch
            return tools.fail(arena, "bad arguments", .{});
        const callback = ctx.call.callback orelse return tools.plainResult(arena, "no callback", false);
        for (1..args.last + 1) |number| {
            const text = arena.print("{{\"n\":{d}}}", .{number}) catch return tools.fail(arena, "out of memory", .{});
            switch (callback.call(callback.ctx, text)) {
                .more => {},
                .done => |json| {
                    var res = tools.plainResult(arena, json, false);
                    res.details_json = json;
                    return res;
                },
                .aborted => return tools.plainResult(arena, "aborted", true),
            }
        }
        return tools.plainResult(arena, "counted", false);
    }
};

test "ctx.tools passes each value of a call to its callback until the callback returns a value" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        var counting: Counting = .{};
        try t.builder.register(counting.tool());
        const Native = struct {
            fn echo(_: *const tools.Tool, _: tools.Context, arena: Allocator, json: []const u8) tools.Result {
                return tools.plainResult(arena, json, false);
            }
        };
        try t.builder.register(.{ .name = "echo", .description = "", .parameters_json = "{}", .execute = Native.echo });
        try t.loadClean(
            \\jig.tool { name = "probe", advance = function(ctx)
            \\  local count = ctx.tools.count.execute
            \\  local seen = {}
            \\  local value, err = count({}, function(item)
            \\    seen[#seen + 1] = ctx.tools.echo.execute({ n = item.n })
            \\    if item.n == 3 then return { total = #seen } end
            \\  end)
            \\  assert(value.total == 3 and err == nil, err)
            \\  assert(seen[3] == '{"n":3}', seen[3])
            \\  assert(count({}, function() return false end) == false)
            \\  assert(count({ last = 2 }, function() end) == "counted")
            \\  assert(count({}, nil) == "no callback")
            \\  local ok, message = pcall(count, {}, function() error("broken", 0) end)
            \\  assert(not ok and message == "broken", message)
            \\  ok, message = pcall(count, {}, function() return print end)
            \\  assert(not ok and message:find("function"), message)
            \\  ok, message = pcall(count, {}, 7)
            \\  assert(not ok and message:find("callback must be a function"), message)
            \\  local out
            \\  ctx.tools.echo.execute({}, function(value) out = value end)
            \\  assert(out == "{}", out)
            \\  local none, why = count({ background = true }, print)
            \\  assert(none == nil and why == "count: a call with a callback cannot run in the background", why)
            \\  ok, message = pcall(coroutine.wrap(function() count({}, print) end))
            \\  assert(not ok and message:find("cannot wait here"), message)
            \\  count({}, function() error("last", 0) end)
            \\end }
        );
        const result = t.call("probe", "{}");
        try testing.expect(result.is_error);
        try testing.expect(std.mem.find(u8, result.text, "last") != null);
        try testing.expectEqual(7, counting.ended.load(.monotonic));
    }
}

test "a call with a callback does not receive the job of the tool that replaced it" {
    var t: TestHost = undefined;
    try t.init(testing.io, .{});
    defer t.deinit();
    var counting: Counting = .{};
    try t.builder.register(counting.tool());
    try t.loadClean(
        \\jig.tool { name = "count", advance = function(ctx)
        \\  result, problem = ctx.tools.count.execute({}, function(item) return item.n end)
        \\  return "ok"
        \\end }
    );
    const made = t.builder.registry();
    var jobs: tools.Jobs = .init(testing.allocator, testing.io);
    defer jobs.deinit();
    t.dir.jobs = &jobs;
    t.dir.metadata.agent_id = "s";
    var ctx = t.dir.context();
    ctx.runtime.?.tools = .{ .registry = &made };
    const started = made.call(ctx, t.dir.arena(), "count", "{\"background\":true}");
    try testing.expectEqualStrings("{\"job\":1}", started.details_json);
    const waited = (try jobs.wait(t.dir.arena(), "s", 1, 10_000, &t.dir.abort, null)).?;
    try testing.expect(waited.report.status != null);
    jobs.stopAll();
    try t.loadClean("assert(result == 1, problem)");
}

test "a step of an extended tool returns its own text while the caller keeps its output" {
    const Greeter = struct {
        fn step(
            _: *const tools.Tool,
            _: tools.Context,
            arena: Allocator,
            _: []const u8,
            saved: ?[]const u8,
        ) tools.Result {
            if (saved == null) return tools.continueWith(arena, .{ .ready = true });
            return tools.plainResult(arena, "hello", false);
        }
    };
    var t: TestHost = undefined;
    try t.init(testing.io, .{});
    defer t.deinit();
    try t.builder.register(.{
        .name = "greet",
        .description = "Greets.",
        .parameters_json = "{}",
        .advance = Greeter.step,
    });
    try t.loadClean(
        \\jig.tool { name = "greet_again", extends = "greet" }
        \\jig.tool { name = "loud", extends = "greet_again", advance = function(ctx, args, state)
        \\  if state == nil then ctx.output("note\n") end
        \\  local text, err, next = ctx.tools.greet_again.advance(args, state)
        \\  assert(not err, err)
        \\  if next then
        \\    assert(next.ready, "the state must be the state that the extended tool returned")
        \\    return nil, nil, next
        \\  end
        \\  return { said = text }
        \\end }
    );
    const result = t.call("loud", "{}");
    try testing.expect(!result.is_error);
    try testing.expectEqualStrings("{\"said\":\"hello\"}", result.details_json);
    try testing.expectEqualStrings("note\n", result.text);
}

test "extending bash shares one CallOutput for spilling and preserves output on timeout" {
    var t: TestHost = undefined;
    try t.init(testing.io, .{});
    defer t.deinit();
    try t.loadClean(
        \\jig.tool { extends = "bash", advance = function(ctx, args)
        \\  return ctx.tools.bash.execute(args)
        \\end }
    );
    const made = t.builder.registry();
    var ctx = t.dir.context();
    ctx.env.spill = .{ .dir = t.dir.tmp.dir, .sub_path = "out", .path = "/abs/out" };
    ctx.runtime.?.tools = .{ .registry = &made };
    ctx.call.call_id = "ext-bash";

    const arena = t.dir.arena();
    const big_args = try arena.print(
        "{{\"command\":\"i=1; while [ $i -le 1200 ]; do printf 'line-%04d-%040d\\\\n' $i $i; " ++
            "i=$((i+1)); done\",\"cwd\":\"{s}\"}}",
        .{t.dir.root},
    );
    const big = made.call(ctx, arena, "bash", big_args);
    try testing.expect(!big.is_error);
    try testing.expect(std.mem.find(u8, big.text, "/abs/out/ext-bash.txt") != null);
    try testing.expect(std.mem.find(u8, big.text, "/abs/out/ext-bash-2.txt") == null);
    try testing.expectEqual(
        @as(usize, 1),
        std.mem.count(u8, big.text, "earlier bytes omitted"),
    );

    ctx.call.call_id = "ext-bash-timeout";
    const timeout_args = try arena.print(
        "{{\"command\":\"echo before-timeout; sleep 30\",\"timeout\":1,\"cwd\":\"{s}\"}}",
        .{t.dir.root},
    );
    const timed_out = made.call(ctx, arena, "bash", timeout_args);
    try testing.expect(timed_out.is_error);
    try testing.expect(std.mem.find(u8, timed_out.text, "before-timeout") != null);
    try testing.expect(std.mem.find(u8, timed_out.text, "timed out") != null);
}

test "tool_result runs for model and script calls, skips extension calls, and allows mutating details" {
    var t: TestHost = undefined;
    try t.init(testing.io, .{});
    defer t.deinit();
    const secret_path = try t.dir.write("secret.txt", "token=sk-abc123\n");
    const plain_path = try t.dir.write("plain.txt", "safe=sk-abc123\n");
    try t.loadClean(
        \\seen_origins = {}
        \\jig.on("tool_result", function(_, event)
        \\  seen_origins[#seen_origins + 1] = event.call.origin .. ":" .. event.call.name
        \\  if event.call.name == "read" and event.details and event.details.path:find("secret.txt", 1, true) then
        \\    event.output = event.output:gsub("sk%-%w+", "[redacted]")
        \\    event.details.content = event.details.content:gsub("sk%-%w+", "[redacted]")
        \\  elseif event.call.name == "read" and event.details and event.details.path:find("plain.txt", 1, true) then
        \\    event.output = event.output:gsub("sk%-%w+", "[out-only]")
        \\  end
        \\end)
        \\jig.tool { name = "ext_read", advance = function(ctx, args)
        \\  local r, err = ctx.tools.read.execute(args)
        \\  assert(err == nil and type(r) == "table" and r.content:find("sk-abc123", 1, true) ~= nil)
        \\  return "ext-ok"
        \\end }
    );
    const made = t.builder.registry();
    var ctx = t.dir.context();
    ctx.runtime.?.tools = .{ .registry = &made };
    const arena = t.dir.arena();

    const ext_args = try arena.print("{{\"path\":\"{s}\"}}", .{secret_path});
    const ext_res = registry.callAsModel(&made, ctx, arena, "ext_read", ext_args);
    try testing.expect(!ext_res.is_error);
    try testing.expectEqualStrings("ext-ok", ext_res.text);

    const script = try arena.print(
        \\local s, err1 = jig.tools.read({{ path = "{s}" }})
        \\assert(err1 == nil and type(s) == "table", tostring(err1))
        \\assert(s.content:find("[redacted]", 1, true) ~= nil, s.content)
        \\assert(s.content:find("sk-abc123", 1, true) == nil, s.content)
        \\local p, err2 = jig.tools.read({{ path = "{s}" }})
        \\assert(err2 == nil and type(p) == "string", type(p))
        \\assert(p:find("[out-only]", 1, true) ~= nil and p:find("sk-abc123", 1, true) == nil, p)
        \\return "script-ok"
    , .{ secret_path, plain_path });
    const lua_args = try std.json.Stringify.valueAlloc(arena, .{ .script = script }, .{});
    const script_res = registry.callAsModel(&made, ctx, arena, "lua", lua_args);
    try testing.expect(!script_res.is_error);
    try testing.expectEqualStrings("script-ok", script_res.text);

    try t.loadClean(
        \\assert(table.concat(seen_origins, ",") == "model:ext_read,script:read,script:read,model:lua",
        \\  table.concat(seen_origins, ","))
    );
}

test "a pending restart ends an extension tool that waits for the next value of a call" {
    const Quiet = struct {
        fn wait(_: *const tools.Tool, ctx: tools.Context, arena: Allocator, _: []const u8) tools.Result {
            var wake: Io.Event = .unset;
            var listener: Latch.Listener = .{ .event = &wake };
            ctx.call.abort.listen(ctx.env.io, &listener);
            defer ctx.call.abort.unlisten(ctx.env.io, &listener);
            wake.waitUncancelable(ctx.env.io);
            return tools.plainResult(arena, "aborted", true);
        }

        fn setLater(io: Io, latch: *Latch) void {
            io.sleep(.fromMilliseconds(20), .awake) catch return;
            latch.set(io);
        }
    };
    var t: TestHost = undefined;
    try t.init(testing.io, .{});
    defer t.deinit();
    try t.builder.register(.{
        .name = "quiet",
        .description = "",
        .parameters_json = "{}",
        .callback = true,
        .execute = Quiet.wait,
    });
    try t.loadClean(
        \\after_wait = false
        \\jig.tool { name = "outer", advance = function(ctx)
        \\  ctx.tools.quiet.execute({}, print)
        \\  after_wait = true
        \\end }
    );
    const made = t.builder.registry();
    var pending: Latch = .{};
    var point: tools.Context.RestartPoint = .{ .pending = &pending };
    var ctx = t.dir.context();
    ctx.runtime.?.tools = .{ .registry = &made };
    ctx.call.restart = &point;
    var setter = try testing.io.concurrent(Quiet.setLater, .{ testing.io, &pending });
    defer setter.cancel(testing.io);
    _ = made.call(ctx, t.dir.arena(), "outer", "{}");
    try testing.expect(point.didYield());
    try testing.expect(!point.inSafeWait());
    try t.loadClean("assert(after_wait == false)");
}

test "examples/tools/watch_pipeline.lua returns the status when the pipeline has finished" {
    const Native = struct {
        fn pipeline(self: *const tools.Tool, _: tools.Context, arena: Allocator, _: []const u8) tools.Result {
            const status: *const []const u8 = @ptrCast(@alignCast(self.ctx orelse unreachable));
            var result = tools.plainResult(arena, "", false);
            result.details_json = arena.print("{{\"status\":\"{s}\"}}", .{status.*}) catch "";
            return result;
        }

        fn changed(_: *const tools.Tool, ctx: tools.Context, arena: Allocator, _: []const u8) tools.Result {
            const callback = ctx.call.callback orelse return tools.plainResult(arena, "no callback", true);
            for ([_][]const u8{
                "{\"type\":\"active\",\"truncated\":false}",
                "{\"type\":\"event\",\"data\":{\"status\":\"running\"}}",
                "{\"type\":\"event\",\"data\":{\"status\":\"failed\"}}",
            }) |item| switch (callback.call(callback.ctx, item)) {
                .more => {},
                .done => |json| {
                    var res = tools.plainResult(arena, json, false);
                    res.details_json = json;
                    return res;
                },
                .aborted => break,
            };
            return tools.plainResult(arena, "access revoked", true);
        }
    };
    for (
        &[_][]const u8{ "running", "success" },
        [_][]const u8{ "pipeline 42: failed", "pipeline 42: success" },
    ) |*now, expected| {
        var seeds = helpers.Sim.seeds();
        defer seeds.deinit();
        while (try seeds.next()) |sim| {
            const io = try sim.io(0);
            var t: TestHost = undefined;
            try t.init(io, .{});
            defer t.deinit();
            try t.builder.register(.{
                .name = "ci__pipeline",
                .description = "",
                .parameters_json = "{}",
                .execute = Native.pipeline,
                .ctx = @ptrCast(@constCast(now)),
            });
            try t.builder.register(.{
                .name = "ci__watch_pipeline_changed",
                .description = "",
                .parameters_json = "{}",
                .callback = true,
                .execute = Native.changed,
            });
            try t.host.setModuleDirs(&.{"examples"});
            try t.loadClean("require('tools.watch_pipeline')");
            const result = t.call("watch_pipeline", "{\"id\":42,\"background\":false}");
            try testing.expectEqualStrings(expected, result.text);
            try testing.expect(!result.is_error);
        }
    }
}

test "examples/judge allowlist, UTF-8 truncation, and strictest-verdict-wins hooks work" {
    var t: TestHost = undefined;
    try t.init(testing.io, .{});
    defer t.deinit();
    try t.host.setPaths(.{
        .config = "/home/me/.config/jig",
        .data = "/home/me/.local/share/jig",
        .state = "/home/me/.local/state/jig",
        .sessions = "/home/me/.local/state/jig/sessions",
    });
    try t.host.setModuleDirs(&.{"examples"});
    try t.loadClean(
        \\local judge = require("judge")
        \\assert(judge.log_dir == "/home/me/.local/state/jig/judge")
        \\
        \\local multi = "alpha \xe2\x80\x94 beta \xc2\xb7 gamma \xf0\x9f\x9a\x80 delta"
        \\for n = 1, #multi do
        \\  assert(utf8.len(judge.allowlist.utf8_prefix(multi, n)) ~= nil)
        \\  assert(utf8.len(judge.allowlist.utf8_suffix(multi, n)) ~= nil)
        \\end
        \\assert(utf8.len(judge.allowlist.trim_str(multi, 36)) ~= nil)
        \\assert(utf8.len(judge.allowlist.tail_str(multi, 12)) ~= nil)
        \\
        \\assert((judge.allowlist.check("edit", { path = "src/a.zig" }, "/work/app")))
        \\assert(not (judge.allowlist.check("edit", { path = ".jj/repo" }, "/work/app")))
        \\assert(not (judge.allowlist.check("edit", { path = "/home/me/.config/jig/init.lua" }, "/work/app")))
        \\assert(not (judge.allowlist.check("edit", { path = "/home/me/.local/state/jig/sessions/x" }, "/work/app")))
        \\assert((judge.allowlist.check("edit", { path = "/home/me/.local/share/jig/memory/a.md" }, "/work/app")))
        \\local tmp_file = jig.fs.path.join(jig.fs.path.temp(), "judge-test.txt")
        \\assert((judge.allowlist.check("edit", { path = tmp_file }, "/work/app")))
        \\
        \\local cmd = "jj git fetch >/dev/null 2>&1 && jj log -r @"
        \\assert((judge.allowlist.check("bash", { command = cmd }, "/work/app")))
        \\assert((judge.allowlist.check("bash", { command = "rg -n foo src/" }, "/work/app")))
        \\assert((judge.allowlist.check("bash", { command = "fd -e zig src/" }, "/work/app")))
        \\assert((judge.allowlist.check("bash", { command = "sort -u a.txt | uniq -c" }, "/work/app")))
        \\assert(not (judge.allowlist.check("bash", { command = "git push --force" }, "/work/app")))
        \\assert(not (judge.allowlist.check("bash", { command = "env rm -rf /tmp/x" }, "/work/app")))
        \\assert(not (judge.allowlist.check("bash", { command = "./rg foo" }, "/work/app")))
        \\assert(not (judge.allowlist.check("bash", { command = "fd -x rm {}" }, "/work/app")))
        \\assert(not (judge.allowlist.check("bash", { command = "rg --pre sh foo" }, "/work/app")))
        \\assert(not (judge.allowlist.check("bash", { command = "sort -o out.txt in.txt" }, "/work/app")))
        \\assert(not (judge.allowlist.check("bash", { command = "uniq in.txt out.txt" }, "/work/app")))
        \\assert((judge.allowlist.check("bash", { command = "sed -n '1,20p' src/a.zig" }, "/work/app")))
        \\assert(not (judge.allowlist.check("bash", { command = "sed 'w out.txt' in.txt" }, "/work/app")))
        \\assert(not (judge.allowlist.check("bash", { command = "sed 's/a/b/w out.txt' in.txt" }, "/work/app")))
        \\assert(not (judge.allowlist.check("bash", { command = "sed --expression='s#a#b#ge' in.txt" }, "/work/app")))
        \\assert(not (judge.allowlist.check("bash", { command = "awk 'BEGIN{print 1 > \"out\"}'"}, "/work/app")))
        \\
        \\jig.on("judge.policy", function(_, e)
        \\  e.policy.z_all = { scope = "all", text = "ALL_RULE" }
        \\  e.policy.a_root = { scope = "root", text = "ROOT_ONLY_RULE" }
        \\end)
        \\local root_sys = judge.build_system_prompt("BASE", { is_subagent = false })
        \\assert(root_sys:find("ROOT_ONLY_RULE", 1, true) < root_sys:find("ALL_RULE", 1, true))
        \\local sub_sys = judge.build_system_prompt("BASE", { is_subagent = true })
        \\assert(not sub_sys:find("ROOT_ONLY_RULE", 1, true))
        \\assert(sub_sys:find("ALL_RULE", 1, true) ~= nil)
        \\
        \\jig.on("judge.evaluate", function(_, e)
        \\  if e.call.canonical == "demo.op" then
        \\    e.results.first = { verdict = "allow", reason = "allow from first" }
        \\  elseif e.call.canonical == "edit" and e.call.args.path == "secret.txt" then
        \\    e.results.guard = { verdict = "deny", reason = "blocked secret" }
        \\  end
        \\end)
        \\jig.on("judge.evaluate", function(_, e)
        \\  if e.call.canonical == "demo.op" then
        \\    e.results.second = { verdict = "deny", reason = "deny wins" }
        \\  end
        \\end)
        \\
        \\local r1 = judge.evaluate_fast({ name = "demo__op", args = {}, cwd = "/work/app" })
        \\assert(r1 and r1.verdict == "deny" and r1.reason == "deny wins")
        \\local r2 = judge.evaluate_fast({ name = "edit", args = { path = "secret.txt" }, cwd = "/work/app" })
        \\assert(r2 and r2.verdict == "deny" and r2.reason == "blocked secret")
        \\
        \\local replay = require("judge.replay")
        \\local sample = jig.fs.path.join(jig.fs.path.temp(), "judge-replay-branch-test.jsonl")
        \\local lines = {
        \\  jig.json.encode({ type = "session", id = "s1", cwd = "/work/app" }),
        \\  jig.json.encode({ type = "user", id = 1, text = "real human prompt" }),
        \\  jig.json.encode({ type = "user", id = 2, parent = 1, text = "abandoned branch prompt" }),
        \\  jig.json.encode({ type = "user", id = 3, parent = 1, from = "ext", text = "spoofed post" }),
        \\  jig.json.encode({
        \\    type = "assistant", id = 4, parent = 3,
        \\    calls = { { id = "c1", name = "bash", args = "{}" } },
        \\  }),
        \\}
        \\assert(jig.fs.write(sample, table.concat(lines, "\n") .. "\n"))
        \\local cases = assert(replay.parse_session_cases(sample))
        \\jig.fs.remove(sample)
        \\assert(#cases == 1)
        \\assert(#cases[1].eval_ctx.human_msgs == 1)
        \\assert(cases[1].eval_ctx.human_msgs[1].text == "real human prompt")
    );
}

test "extends wrapper forwarding to replaced tool does not increase nesting depth" {
    const DepthProbe = struct {
        fn exec(_: *const tools.Tool, ctx: tools.Context, arena: Allocator, _: []const u8) tools.Result {
            const depth = if (ctx.runtime) |rt| (if (rt.tools) |av| av.depth else 255) else 255;
            const text = arena.print("{d}", .{depth}) catch "oom";
            return tools.plainResult(arena, text, false);
        }
    };
    var t: TestHost = undefined;
    try t.init(testing.io, .{});
    defer t.deinit();
    try t.builder.register(.{
        .name = "probe",
        .description = "",
        .parameters_json = "{}",
        .execute = DepthProbe.exec,
    });
    try t.loadClean(
        \\jig.tool {
        \\  extends = "probe",
        \\  advance = function(ctx, args)
        \\    return ctx.tools.probe.execute(args)
        \\  end,
        \\}
        \\jig.tool {
        \\  name = "outer",
        \\  advance = function(ctx, args)
        \\    return ctx.tools.probe.execute(args)
        \\  end,
        \\}
    );
    const direct = t.call("probe", "{}");
    try testing.expect(!direct.is_error);
    try testing.expectEqualStrings("0", direct.text);

    const nested = t.call("outer", "{}");
    try testing.expect(!nested.is_error);
    try testing.expectEqualStrings("1", nested.text);
}

test "extension ctx.async runs concurrent ctx.tools, jig.exec, jig.models.text, and jig.time.sleep" {
    const BarrierTool = struct {
        const Self = @This();
        entered: std.atomic.Value(u32) = .init(0),
        ready: Io.Event = .unset,

        fn exec(
            self_tool: *const tools.Tool,
            ctx: tools.Context,
            arena: Allocator,
            args_json: []const u8,
        ) tools.Result {
            const self: *Self = @ptrCast(@alignCast(self_tool.ctx orelse unreachable));
            if (self.entered.fetchAdd(1, .acq_rel) + 1 >= 2) {
                self.ready.set(ctx.env.io);
            }
            self.ready.waitTimeout(ctx.env.io, .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } }) catch
                return tools.plainResult(arena, "barrier timeout", true);
            return tools.plainResult(arena, arena.dupe(u8, args_json) catch "oom", false);
        }
    };
    const ModelStub = struct {
        fn chat(_: *anyopaque, arena: Allocator, req: provider.ChatRequest) provider.ChatOutcome {
            const prompt = if (req.messages.len > 0) switch (req.messages[0]) {
                .user => |u| u.text,
                else => "",
            } else "";
            return .{ .ok = .{
                .text = arena.print("reply:{s}", .{prompt}) catch return .oom,
                .thinking = "",
                .finish = .stop,
                .model = "stub/m",
                .usage = .{},
            } };
        }
    };

    var t: TestHost = undefined;
    try t.init(testing.io, .{});
    defer t.deinit();
    var barrier: BarrierTool = .{};
    try t.builder.register(.{
        .name = "sync_tool",
        .description = "",
        .parameters_json = "{}",
        .execute = BarrierTool.exec,
        .ctx = &barrier,
    });
    t.host.core.chat = ModelStub.chat;

    try t.loadClean(
        \\jig.tool {
        \\  name = "fanout",
        \\  advance = function(ctx)
        \\    local results, errors = ctx.async.all(
        \\      function() return ctx.tools.sync_tool.execute({ id = 1 }) end,
        \\      function() return ctx.tools.sync_tool.execute({ id = 2 }) end,
        \\      function()
        \\        local r, err = jig.exec({ "echo", "hello" })
        \\        assert(err == nil)
        \\        return r.stdout:gsub("%s+$", "")
        \\      end,
        \\      function()
        \\        local reply, err = jig.models.text({ prompt = "hi" })
        \\        assert(err == nil)
        \\        return reply.text
        \\      end,
        \\      function()
        \\        assert(jig.time.sleep(0.01) == true)
        \\        return "slept"
        \\      end
        \\    )
        \\    for i = 1, 5 do assert(errors[i] == nil, tostring(errors[i])) end
        \\    return table.concat({ results[1], results[2], results[3], results[4], results[5] }, "|")
        \\  end,
        \\}
    );
    const res = t.call("fanout", "{}");
    try testing.expect(!res.is_error);
    try testing.expect(std.mem.find(u8, res.text, "hello|reply:hi|slept") != null);
}

test "extension ctx.async cancels in-flight ctx.tools, jig.models.text, ctx.wait, and watched calls" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        const SlowTool = struct {
            const Self = @This();
            started: Io.Event = .unset,
            aborted: std.atomic.Value(bool) = .init(false),
            finished: Io.Event = .unset,

            fn exec(self_tool: *const tools.Tool, ctx: tools.Context, arena: Allocator, _: []const u8) tools.Result {
                const self: *Self = @ptrCast(@alignCast(self_tool.ctx orelse unreachable));
                self.started.set(ctx.env.io);
                defer self.finished.set(ctx.env.io);
                var wake: Io.Event = .unset;
                var listener: Latch.Listener = .{ .event = &wake };
                ctx.call.abort.listen(ctx.env.io, &listener);
                defer ctx.call.abort.unlisten(ctx.env.io, &listener);
                wake.waitTimeout(ctx.env.io, .{ .duration = .{
                    .raw = .fromSeconds(10),
                    .clock = .awake,
                } }) catch |err| switch (err) {
                    error.Timeout, error.Canceled => {},
                };
                if (ctx.call.abort.isSet()) self.aborted.store(true, .release);
                return tools.plainResult(arena, "aborted", true);
            }
        };
        const SlowWait = struct {
            const Self = @This();
            io: Io,
            canceled: std.atomic.Value(bool) = .init(false),
            finished: Io.Event = .unset,

            fn wait(
                self: *Self,
                _: Allocator,
                _: ?[]const u8,
                _: []const u8,
                abort: *const Latch,
                cancel: ?*const Latch,
            ) Core.WaitResult {
                var wake: Io.Event = .unset;
                var l1: Latch.Listener = .{ .event = &wake };
                var l2: Latch.Listener = .{ .event = &wake };
                abort.listen(self.io, &l1);
                defer abort.unlisten(self.io, &l1);
                if (cancel) |c_latch| c_latch.listen(self.io, &l2);
                defer if (cancel) |c_latch| c_latch.unlisten(self.io, &l2);
                wake.waitTimeout(self.io, .{ .duration = .{
                    .raw = .fromSeconds(10),
                    .clock = .awake,
                } }) catch |err| switch (err) {
                    error.Timeout, error.Canceled => {},
                };
                if (cancel) |c_latch| if (c_latch.isSet()) self.canceled.store(true, .release);
                self.finished.set(self.io);
                return .{ .err = "canceled" };
            }
        };
        const SlowModel = struct {
            const Self = @This();
            io: Io,
            canceled: std.atomic.Value(bool) = .init(false),
            finished: Io.Event = .unset,

            fn chat(self: *Self, _: Allocator, req: provider.ChatRequest) provider.ChatOutcome {
                var wake: Io.Event = .unset;
                var listener: Latch.Listener = .{ .event = &wake };
                if (req.cancel) |c_latch| c_latch.listen(self.io, &listener);
                defer if (req.cancel) |c_latch| c_latch.unlisten(self.io, &listener);
                wake.waitTimeout(self.io, .{ .duration = .{
                    .raw = .fromSeconds(10),
                    .clock = .awake,
                } }) catch |err| switch (err) {
                    error.Timeout, error.Canceled => {},
                };
                if (req.cancel) |c_latch| if (c_latch.isSet()) self.canceled.store(true, .release);
                self.finished.set(self.io);
                return .{ .err = "interrupted" };
            }
        };
        const StubCtx = struct {
            const Self = @This();
            wait_stub: SlowWait,
            model_stub: SlowModel,

            fn waitFn(
                raw: *anyopaque,
                arena: Allocator,
                from: ?[]const u8,
                target: []const u8,
                abort: *const Latch,
                cancel: ?*const Latch,
            ) Core.WaitResult {
                const self: *Self = @ptrCast(@alignCast(raw));
                return self.wait_stub.wait(arena, from, target, abort, cancel);
            }

            fn chatFn(raw: *anyopaque, arena: Allocator, req: provider.ChatRequest) provider.ChatOutcome {
                const self: *Self = @ptrCast(@alignCast(raw));
                return self.model_stub.chat(arena, req);
            }
        };

        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        var slow_tool: SlowTool = .{};
        var slow_watched: SlowTool = .{};
        var stubs: StubCtx = .{
            .wait_stub = .{ .io = io },
            .model_stub = .{ .io = io },
        };
        try t.builder.register(.{
            .name = "slow_tool",
            .description = "",
            .parameters_json = "{}",
            .execute = SlowTool.exec,
            .ctx = &slow_tool,
        });
        try t.builder.register(.{
            .name = "slow_watched",
            .description = "",
            .parameters_json = "{}",
            .callback = true,
            .execute = SlowTool.exec,
            .ctx = &slow_watched,
        });
        t.host.core.ctx = &stubs;
        t.host.core.wait = StubCtx.waitFn;
        t.host.core.chat = StubCtx.chatFn;

        try t.loadClean(
            \\jig.tool {
            \\  name = "cancel_all",
            \\  advance = function(ctx)
            \\    local ok1, err1 = ctx.async.timeout(0.05, function()
            \\      return ctx.tools.slow_tool.execute({})
            \\    end)
            \\    assert(ok1 == false and err1 == "timeout")
            \\
            \\    local ok2, err2 = ctx.async.timeout(0.05, function()
            \\      return ctx.tools.slow_watched.execute({}, function() end)
            \\    end)
            \\    assert(ok2 == false and err2 == "timeout")
            \\
            \\    local ok3, err3 = ctx.async.timeout(0.05, function()
            \\      return ctx.wait("s/1")
            \\    end)
            \\    assert(ok3 == false and err3 == "timeout")
            \\
            \\    local ok4, err4 = ctx.async.timeout(0.05, function()
            \\      return jig.models.text({ prompt = "slow" })
            \\    end)
            \\    assert(ok4 == false and err4 == "timeout")
            \\    return "all_canceled"
            \\  end,
            \\}
        );
        const res = t.call("cancel_all", "{}");
        try testing.expect(!res.is_error);
        try testing.expectEqualStrings("all_canceled", res.text);
        try testing.expect(slow_tool.aborted.load(.acquire));
        try testing.expect(slow_tool.finished.isSet());
        try testing.expect(slow_watched.aborted.load(.acquire));
        try testing.expect(slow_watched.finished.isSet());
        try testing.expect(stubs.wait_stub.canceled.load(.acquire));
        try testing.expect(stubs.wait_stub.finished.isSet());
        try testing.expect(stubs.model_stub.canceled.load(.acquire));
        try testing.expect(stubs.model_stub.finished.isSet());
    }
}

test "extension ctx.async cancels in-flight jig.exec promptly" {
    var t: TestHost = undefined;
    try t.init(testing.io, .{});
    defer t.deinit();
    try t.loadClean(
        \\jig.tool {
        \\  name = "cancel_exec",
        \\  advance = function(ctx)
        \\    local ok, err = ctx.async.timeout(0.05, function()
        \\      return jig.exec({ "sleep", "10" })
        \\    end)
        \\    assert(ok == false and err == "timeout")
        \\    return "exec_canceled"
        \\  end,
        \\}
    );
    const res = t.call("cancel_exec", "{}");
    try testing.expect(!res.is_error);
    try testing.expectEqualStrings("exec_canceled", res.text);
}

test "a later callback can wait for a task" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();

        try t.loadClean(
            \\jig.tool {
            \\  name = "begin",
            \\  advance = function(ctx)
            \\    saved = ctx.async.start(function() jig.time.sleep(10); return "late" end)
            \\    return tostring(saved:done())
            \\  end,
            \\}
            \\jig.tool {
            \\  name = "join",
            \\  advance = function(ctx)
            \\    assert(ctx.async.waitany(saved) == saved)
            \\    return select(2, saved:wait())
            \\  end,
            \\}
        );
        try testing.expectEqualStrings("false", t.call("begin", "{}").text);
        try testing.expectEqualStrings("late", t.call("join", "{}").text);
        try testing.expectEqualStrings("late", t.call("join", "{}").text);
    }
}

test "extension ctx.async preserves multiple returns, nil holes, error isolation, idempotent wait, and validation" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();

        try t.loadClean(
            \\jig.tool {
            \\  name = "semantics",
            \\  advance = function(ctx)
            \\    local ok, err = pcall(ctx.async.start, "not a fn")
            \\    assert(not ok and tostring(err):find("ctx.async.start expects a function", 1, true), tostring(err))
            \\
            \\    local in_co = coroutine.wrap(function()
            \\      return ctx.async.start(function() return 1 end)
            \\    end)()
            \\    assert(select(2, in_co:wait()) == 1)
            \\
            \\    local multi = ctx.async.start(function()
            \\      jig.time.sleep(0.05)
            \\      return 1, nil, "three", nil
            \\    end)
            \\    assert(multi:done() == false)
            \\    local function pack(...) return { n = select("#", ...), ... } end
            \\    local r1 = pack(multi:wait())
            \\    assert(multi:done() == true)
            \\    assert(r1.n == 5 and r1[1] == true and r1[2] == 1 and r1[3] == nil)
            \\    assert(r1[4] == "three" and r1[5] == nil)
            \\    multi:cancel()
            \\    local r2 = pack(multi:wait())
            \\    assert(r2.n == 5 and r2[1] == true and r2[2] == 1 and r2[3] == nil)
            \\    assert(r2[4] == "three" and r2[5] == nil)
            \\
            \\    local fail_t = ctx.async.start(function()
            \\      error("boom", 0)
            \\    end)
            \\    local sibling = ctx.async.start(function()
            \\      jig.time.sleep(0.05)
            \\      return "alive"
            \\    end)
            \\    local fok, ferr = fail_t:wait()
            \\    assert(fok == false and ferr == "boom", tostring(ferr))
            \\    local sok, sval = sibling:wait()
            \\    assert(sok == true and sval == "alive", tostring(sval))
            \\
            \\    local self_t
            \\    self_t = ctx.async.start(function()
            \\      jig.time.sleep(0.05)
            \\      return self_t:wait()
            \\    end)
            \\    local self_ok, self_err = self_t:wait()
            \\    assert(self_ok == false and tostring(self_err):find("cannot wait on self", 1, true))
            \\
            \\    local inner_closed, nested = false, nil
            \\    local outer = ctx.async.start(function(tctx)
            \\      nested = tctx.async.start(function() jig.time.sleep(1); return "nested" end)
            \\      tctx.async.all(function()
            \\        local g <close> = setmetatable({}, { __close = function() inner_closed = true end })
            \\        jig.time.sleep(10)
            \\      end)
            \\    end)
            \\    jig.time.sleep(0.05)
            \\    outer:cancel()
            \\    outer:cancel()
            \\    local cok, cerr = outer:wait()
            \\    assert(cok == false and cerr == "canceled", tostring(cerr))
            \\    assert(inner_closed == true)
            \\    local nok, nval = nested:wait()
            \\    assert(nok == true and nval == "nested", tostring(nval))
            \\    return "ok"
            \\  end,
            \\}
        );
        const res = t.call("semantics", "{}");
        try testing.expect(!res.is_error);
        try testing.expectEqualStrings("ok", res.text);
    }
}

test "extension ctx.async waitany, race, all, timeout, and __close semantics" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();

        try t.loadClean(
            \\jig.tool {
            \\  name = "combinators",
            \\  advance = function(ctx)
            \\    assert(not pcall(ctx.async.waitany))
            \\    assert(not pcall(ctx.async.waitany, 123))
            \\    assert(not pcall(ctx.async.race))
            \\    assert(not pcall(ctx.async.race, 123))
            \\    assert(not pcall(ctx.async.all, 123))
            \\    assert(not pcall(ctx.async.timeout, -1, function() end))
            \\    assert(not pcall(ctx.async.timeout, 0 / 0, function() end))
            \\    assert(not pcall(ctx.async.timeout, 1 / 0, function() end))
            \\    assert(not pcall(ctx.async.timeout, 1, "bad"))
            \\
            \\    local er, ee = ctx.async.all()
            \\    assert(next(er) == nil and next(ee) == nil)
            \\
            \\    local d1 = ctx.async.start(function() return "first" end)
            \\    local d2 = ctx.async.start(function() return "second" end)
            \\    assert(d1:wait() and d2:wait())
            \\    assert(ctx.async.waitany(d1, d2) == d1)
            \\    assert(ctx.async.waitany(d2, d1) == d2)
            \\
            \\    local slow = ctx.async.start(function() jig.time.sleep(10); return "slow" end)
            \\    local fast = ctx.async.start(function() jig.time.sleep(0.05); return "fast" end)
            \\    assert(ctx.async.waitany(slow, fast) == fast)
            \\    slow:cancel()
            \\    local sok, serr = slow:wait()
            \\    assert(sok == false and serr == "canceled")
            \\
            \\    local loser_drained = false
            \\    local idx, wok, a, b, c = ctx.async.race(
            \\      function()
            \\        local g <close> = setmetatable({}, { __close = function() loser_drained = true end })
            \\        jig.time.sleep(10)
            \\        return "loser"
            \\      end,
            \\      function()
            \\        jig.time.sleep(0.05)
            \\        return "win", nil, 3
            \\      end
            \\    )
            \\    assert(idx == 2 and wok == true and a == "win" and b == nil and c == 3)
            \\    assert(loser_drained == true)
            \\
            \\    local tok, ta, tb = ctx.async.timeout(1, function()
            \\      jig.time.sleep(0.05)
            \\      return "done", 7
            \\    end)
            \\    assert(tok == true and ta == "done" and tb == 7)
            \\
            \\    local order = {}
            \\    local ok_close = pcall(function()
            \\      local outer <close> = setmetatable({}, {
            \\        __close = function() order[#order + 1] = "outer" end,
            \\      })
            \\      local t <close> = ctx.async.start(function()
            \\        local inner <close> = setmetatable({}, {
            \\          __close = function() order[#order + 1] = "inner" end,
            \\        })
            \\        jig.time.sleep(10)
            \\      end)
            \\      jig.time.sleep(0.05)
            \\      error("unwind")
            \\    end)
            \\    assert(not ok_close)
            \\    assert(order[1] == "inner" and order[2] == "outer")
            \\
            \\    local nr, ne = ctx.async.all(
            \\      function()
            \\        local ir, ie = ctx.async.all(
            \\          function() jig.time.sleep(0.05); return 10 end,
            \\          function() jig.time.sleep(0.05); return 20 end
            \\        )
            \\        assert(ie[1] == nil and ie[2] == nil)
            \\        return ir[1] + ir[2]
            \\      end,
            \\      function() error("fail2", 0) end
            \\    )
            \\    assert(nr[1] == 30 and ne[1] == nil and nr[2] == nil and ne[2] == "fail2")
            \\    return "ok"
            \\  end,
            \\}
        );
        const res = t.call("combinators", "{}");
        try testing.expect(!res.is_error);
        try testing.expectEqualStrings("ok", res.text);
    }
}

test "extension ctx.async enforces live task cap and queues beyond 16 concurrent waits" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();

        try t.loadClean(
            \\jig.tool {
            \\  name = "caps",
            \\  advance = function(ctx)
            \\    local fns = {}
            \\    for i = 1, 20 do
            \\      fns[i] = function()
            \\        assert(jig.time.sleep(0.05) == true)
            \\        return i
            \\      end
            \\    end
            \\    local r, e = ctx.async.all(table.unpack(fns))
            \\    for i = 1, 20 do
            \\      assert(e[i] == nil and r[i] == i)
            \\    end
            \\
            \\    local ok, err = pcall(function()
            \\      local tasks = {}
            \\      local guard <close> = setmetatable({}, {
            \\        __close = function()
            \\          for i = 1, #tasks do tasks[i]:cancel() end
            \\        end,
            \\      })
            \\      for i = 1, 260 do
            \\        tasks[i] = ctx.async.start(function() jig.time.sleep(10) end)
            \\      end
            \\    end)
            \\    assert(not ok and tostring(err):find("too many tasks", 1, true), tostring(err))
            \\    return "capped"
            \\  end,
            \\}
        );
        const res = t.call("caps", "{}");
        try testing.expect(!res.is_error);
        try testing.expectEqualStrings("capped", res.text);
    }
}

test "extension root ctx.tools image result survives work scratch teardown" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        const ImageTool = struct {
            fn exec(_: *const tools.Tool, _: tools.Context, arena: Allocator, _: []const u8) tools.Result {
                const data = arena.dupe(u8, "PNGDATA") catch return tools.plainResult(arena, "oom", true);
                const images = arena.alloc(tools.Image, 1) catch return tools.plainResult(arena, "oom", true);
                images[0] = .{ .media_type = "image/png", .data = data };
                return .{ .text = "img", .images = images };
            }
        };
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        try t.builder.register(.{
            .name = "img_tool",
            .description = "",
            .parameters_json = "{}",
            .execute = ImageTool.exec,
        });
        try t.loadClean(
            \\jig.tool {
            \\  name = "wrap_img",
            \\  advance = function(ctx)
            \\    return ctx.tools.img_tool.execute({})
            \\  end,
            \\}
        );
        const res = t.call("wrap_img", "{}");
        try testing.expect(!res.is_error);
        try testing.expectEqual(@as(usize, 1), res.images.len);
        try testing.expectEqualStrings("PNGDATA", res.images[0].data);
    }
}

test "extension ctx.async skips post-wait side effects, cancels queued waits safely, and cleans dialog waits" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();

        try t.loadClean(
            \\jig.tool {
            \\  name = "regressions",
            \\  advance = function(ctx)
            \\    local post_wait_ran = false
            \\    local closed_child = false
            \\    local t1 = ctx.async.start(function()
            \\      local g <close> = setmetatable({}, { __close = function() closed_child = true end })
            \\      jig.time.sleep(10)
            \\      post_wait_ran = true
            \\    end)
            \\    jig.time.sleep(0.05)
            \\    t1:cancel()
            \\    local ok1, err1 = t1:wait()
            \\    assert(ok1 == false and err1 == "canceled")
            \\    assert(closed_child == true)
            \\    assert(post_wait_ran == false)
            \\
            \\    local queued_closed = false
            \\    local queued_after = false
            \\    local fns = {}
            \\    for i = 1, 16 do fns[i] = function() jig.time.sleep(10) end end
            \\    fns[17] = function()
            \\      local g <close> = setmetatable({}, { __close = function() queued_closed = true end })
            \\      jig.time.sleep(10)
            \\      queued_after = true
            \\    end
            \\    local queued = ctx.async.start(function() ctx.async.all(table.unpack(fns)) end)
            \\    jig.time.sleep(0.05)
            \\    queued:cancel()
            \\    local qok, qerr = queued:wait()
            \\    assert(qok == false and qerr == "canceled")
            \\    assert(queued_closed == true)
            \\    assert(queued_after == false)
            \\    return "clean"
            \\  end,
            \\}
        );
        const res = t.call("regressions", "{}");
        try testing.expect(!res.is_error);
        try testing.expectEqualStrings("clean", res.text);
    }
}

test "extension ctx.async clears UI call waiting flag on queued cancel and stops self-canceled done waits" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var fake: FakeUiCore = .{ .io = io };
        defer fake.deinit();
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        t.host.core = fake.coreHooks();

        try t.loadClean(
            \\jig.tool {
            \\  name = "check_queued_ui_and_done_cancel",
            \\  advance = function(ctx)
            \\    local call = assert(jig.ui.action("nvim.cursor"))
            \\    local fns = {}
            \\    for i = 1, 16 do fns[i] = function() jig.time.sleep(10) end end
            \\    fns[17] = function()
            \\      local iter, s, v = call:results()
            \\      iter(s, v)
            \\    end
            \\    local queued = ctx.async.start(function() ctx.async.all(table.unpack(fns)) end)
            \\    jig.time.sleep(0.05)
            \\    queued:cancel()
            \\    local qok, qerr = queued:wait()
            \\    assert(qok == false and qerr == "canceled")
            \\    local can_reopen = pcall(function() return call:results() end)
            \\    assert(can_reopen == true)
            \\    call:cancel()
            \\
            \\    local done_t = ctx.async.start(function() return "done" end)
            \\    assert(done_t:wait())
            \\    local reached_after_wait = false
            \\    local reached_after_waitany = false
            \\    local gate = ctx.async.start(function() jig.time.sleep(0.05) end)
            \\    local c1
            \\    c1 = ctx.async.start(function()
            \\      gate:wait()
            \\      c1:cancel()
            \\      done_t:wait()
            \\      reached_after_wait = true
            \\    end)
            \\    local c2
            \\    c2 = ctx.async.start(function()
            \\      gate:wait()
            \\      c2:cancel()
            \\      ctx.async.waitany(done_t)
            \\      reached_after_waitany = true
            \\    end)
            \\    local ok1, err1 = c1:wait()
            \\    local ok2, err2 = c2:wait()
            \\    assert(ok1 == false and err1 == "canceled")
            \\    assert(ok2 == false and err2 == "canceled")
            \\    assert(reached_after_wait == false)
            \\    assert(reached_after_waitany == false)
            \\    return "ok"
            \\  end,
            \\}
        );
        const res = t.call("check_queued_ui_and_done_cancel", "{}");
        try testing.expectEqualStrings("ok", res.text);
        try testing.expect(!res.is_error);
    }
}

test "extension ctx.async external abort breaks mutual task wait cycle and dialog wait leaves no dangling wait" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        var entered: Io.Event = .unset;
        const SignalTool = struct {
            fn exec(self_tool: *const tools.Tool, ctx: tools.Context, arena: Allocator, _: []const u8) tools.Result {
                const ev: *Io.Event = @ptrCast(@alignCast(self_tool.ctx orelse unreachable));
                ev.set(ctx.env.io);
                return tools.plainResult(arena, "ok", false);
            }
        };
        try t.builder.register(.{
            .name = "signal",
            .description = "",
            .parameters_json = "{}",
            .execute = SignalTool.exec,
            .ctx = &entered,
        });
        try t.loadClean(
            \\jig.tool {
            \\  name = "cycle",
            \\  advance = function(ctx)
            \\    local a, b
            \\    local gate = ctx.async.start(function() jig.time.sleep(0.05) end)
            \\    a = ctx.async.start(function()
            \\      gate:wait()
            \\      return b:wait()
            \\    end)
            \\    b = ctx.async.start(function()
            \\      gate:wait()
            \\      return a:wait()
            \\    end)
            \\    ctx.tools.signal.execute({})
            \\    return a:wait()
            \\  end,
            \\}
        );
        const Aborter = struct {
            fn run(run_io: Io, ev: *Io.Event, abort: *Latch) void {
                ev.waitUncancelable(run_io);
                run_io.sleep(.fromMilliseconds(10), .awake) catch return;
                abort.set(run_io);
            }
        };
        var aborter = try io.concurrent(Aborter.run, .{ io, &entered, &t.dir.abort });
        defer aborter.cancel(io);
        const res = t.call("cycle", "{}");
        aborter.await(io);
        try testing.expect(res.is_error);
        try testing.expect(std.mem.find(u8, res.text, "interrupted") != null);
    }
}

test "extension ctx.async canceled child dialog wait cleans host waits and Host destroy drains awaiting" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        var fake: FakeDialoger = .{ .io = io };
        defer fake.deinit();
        t.host.core = fake.coreHooks();

        try t.loadClean(
            \\jig.tool {
            \\  name = "canceled_dialog",
            \\  advance = function(ctx)
            \\    local dlg = jig.ui.dialog({
            \\      items = { { text = "Q?", options = { "a", "b" } } },
            \\    })
            \\    local gate = ctx.async.start(function() jig.time.sleep(0.05) end)
            \\    local child
            \\    child = ctx.async.start(function()
            \\      gate:wait()
            \\      child:cancel()
            \\      return dlg:wait()
            \\    end)
            \\    local ok, err = child:wait()
            \\    assert(ok == false and err == "canceled", tostring(err))
            \\
            \\    local fns = {}
            \\    for i = 1, 16 do fns[i] = function() jig.time.sleep(10) end end
            \\    fns[17] = function() return dlg:wait() end
            \\    local queued_dlg = ctx.async.start(function() ctx.async.all(table.unpack(fns)) end)
            \\    jig.time.sleep(0.05)
            \\    queued_dlg:cancel()
            \\    local qok, qerr = queued_dlg:wait()
            \\    assert(qok == false and qerr == "canceled", tostring(qerr))
            \\    dlg:close()
            \\    return "ok"
            \\  end,
            \\}
        );
        const res = t.call("canceled_dialog", "{}");
        try testing.expectEqualStrings("ok", res.text);
        try testing.expect(!res.is_error);
        {
            const guard = t.host.waits.lock(io);
            defer guard.unlock(io);
            try testing.expectEqual(@as(usize, 0), guard.value.count());
        }
    }
}

test "a Lua converter converts the content of a surface that a Lua action sets" {
    const io = testing.io;
    var t: TestHost = undefined;
    try t.init(io, .{});
    defer t.deinit();

    try t.load(
        \\convert_calls = 0
        \\jig.converter({
        \\  from = "image/svg+xml",
        \\  to = "image/png",
        \\  convert = function(_, input)
        \\    assert(input.mime == "image/svg+xml")
        \\    assert(input.data:find("<svg>", 1, true) ~= nil)
        \\    convert_calls = convert_calls + 1
        \\    return { mime = "image/png", data = "\137PNG\r\n\26\nfrom-lua" }
        \\  end,
        \\})
        \\jig.action({
        \\  name = "demo.show_diagram",
        \\  label = "Show diagram",
        \\  execute = function()
        \\    jig.ui.surfaces.set("diag", {
        \\      title = "Diagram",
        \\      body = { {
        \\        bundle = {
        \\          ["image/svg+xml"] = "<svg><circle r=\"4\"/></svg>",
        \\          ["text/plain"] = "Circle diagram",
        \\        },
        \\      } },
        \\    }, { open = true })
        \\    return "shown"
        \\  end,
        \\})
        \\jig.tool({
        \\  name = "convert_count",
        \\  advance = function() return tostring(convert_calls) end,
        \\})
    );

    var jobs: tools.Jobs = .init(testing.allocator, io);
    defer jobs.deinit();
    const made = t.builder.registry();
    var script: provider_testing.Scripted = .init(io, &.{});
    defer script.deinit();

    var log: protocol_testing.EventLog(protocol.Message) = .{ .io = io, .skip = protocol_testing.isActionState };
    defer log.deinit();
    const model: models.Entry = .{
        .name = "model",
        .id = "provider/model",
        .provider = "fake",
        .context_window = 100_000,
        .max_output = 0,
    };
    const core = try Core.init(testing.allocator, io, .{
        .environ = .empty,
        .providers = &.{.{ .name = "fake", .provider = script.asProvider() }},
        .base_prompt = "system",
        .registry = &made,
        .jobs = &jobs,
        .caller = t.host.caller(),
        .models = (&model)[0..1],
        .model = 0,
        .cwd = t.dir.root,
        .session_id = "s",
    });
    defer core.deinit();
    defer {
        t.host.sink = null;
        t.host.core = .{};
    }
    t.host.sink = core.notifier();
    t.host.core = .from(core);
    try core.start();
    defer core.stop();

    const link = try core.connect(log.deliveries(), null);
    defer link.close();
    const tui_accept = try testing.allocator.alloc([]const u8, 2);
    tui_accept[0] = try testing.allocator.dupe(u8, "text/*");
    tui_accept[1] = try testing.allocator.dupe(u8, "image/png");
    try testing.expect(link.requests().send(.{ .id = 0, .method = .{ .attach = .{
        .version = protocol.version,
        .accept = tui_accept,
    } } }));
    try testing.expect(link.requests().send(.{
        .id = 1,
        .method = .{ .subscribe = .{ .agent = try testing.allocator.dupe(u8, "s") } },
    }));
    try log.waitFor(.response, 2);

    try testing.expect(link.requests().send(.{
        .id = 2,
        .method = .{ .action_run = .{
            .agent = try testing.allocator.dupe(u8, "s"),
            .name = try testing.allocator.dupe(u8, "demo.show_diagram"),
        } },
    }));
    try log.waitFor(.response, 3);
    try log.waitFor(.surface_updated, 1);
    log.collect();
    const surface = for (log.events.items) |event| {
        if (event == .surface_updated) break event.surface_updated;
    } else return error.TestExpectedEqual;
    try testing.expect(surface.open);
    try testing.expectEqualStrings("Circle diagram", surface.parts[0].bundle.plain().?);

    for (3..5) |id| {
        try testing.expect(link.requests().send(.{ .id = @intCast(id), .method = .{ .content_read = .{
            .id = try testing.allocator.dupe(u8, surface.parts[0].deferred.?.id),
        } } }));
        try log.waitFor(.response, id + 1);
        log.collect();
        const result = log.events.items[log.events.items.len - 1].response.outcome.result.content_read.?;
        try testing.expectEqualStrings("image/png", result.mime);
        var want_buf: [64]u8 = undefined;
        const want = std.base64.standard.Encoder.encode(&want_buf, "\x89PNG\r\n\x1a\nfrom-lua");
        try testing.expectEqualStrings(want, result.value.text);
    }
    const count_res = t.call("convert_count", "{}");
    try testing.expectEqualStrings("1", count_res.text);
}

test "a core that stops interrupts a running Lua converter" {
    const io = testing.io;
    var t: TestHost = undefined;
    try t.init(io, .{});
    defer t.deinit();

    try t.load(
        \\jig.converter({
        \\  from = "image/svg+xml",
        \\  to = "image/png",
        \\  convert = function()
        \\    jig.notify("converter-entered")
        \\    jig.time.sleep(60)
        \\    return { mime = "image/png", data = "\137PNG\r\n\26\nlate" }
        \\  end,
        \\})
    );

    var jobs: tools.Jobs = .init(testing.allocator, io);
    defer jobs.deinit();
    const made = t.builder.registry();
    var script: provider_testing.Scripted = .init(io, &.{});
    defer script.deinit();

    var log: protocol_testing.EventLog(protocol.Message) = .{ .io = io, .skip = protocol_testing.isActionState };
    defer log.deinit();
    const model: models.Entry = .{
        .name = "model",
        .id = "provider/model",
        .provider = "fake",
        .context_window = 100_000,
        .max_output = 0,
    };
    const core = try Core.init(testing.allocator, io, .{
        .environ = .empty,
        .providers = &.{.{ .name = "fake", .provider = script.asProvider() }},
        .base_prompt = "system",
        .registry = &made,
        .jobs = &jobs,
        .caller = t.host.caller(),
        .models = (&model)[0..1],
        .model = 0,
        .cwd = t.dir.root,
        .session_id = "s",
    });
    defer core.deinit();
    defer {
        t.host.sink = null;
        t.host.core = .{};
    }
    t.host.sink = core.notifier();
    t.host.core = .from(core);
    try core.start();
    defer core.stop();

    const link = try core.connect(log.deliveries(), null);
    defer link.close();
    const accept = try testing.allocator.alloc([]const u8, 1);
    accept[0] = try testing.allocator.dupe(u8, "image/png");
    try testing.expect(link.requests().send(.{ .id = 0, .method = .{ .attach = .{
        .version = protocol.version,
        .accept = accept,
    } } }));
    try testing.expect(link.requests().send(.{
        .id = 1,
        .method = .{ .subscribe = .{ .agent = try testing.allocator.dupe(u8, "s") } },
    }));
    try log.waitFor(.response, 2);

    const parts = [_]tools.content.Part{.{
        .bundle = .{ .entries = &.{
            .{ .mime = tools.content.mime_svg, .value = .{ .text = "<svg id=\"interrupt\"/>" } },
        } },
    }};
    try core.setSurface(.{ .id = "blocking", .title = "Blocking", .parts = &parts });
    try log.waitFor(.surface_updated, 1);
    log.collect();
    const surface = log.events.items[log.events.items.len - 1].surface_updated;
    try testing.expect(link.requests().send(.{ .id = 2, .method = .{ .content_read = .{
        .id = try testing.allocator.dupe(u8, surface.parts[0].deferred.?.id),
    } } }));
    try log.waitFor(.notice, 1);

    core.stop();
}

test "Lua step forwards false state and reads fresh arguments" {
    var t: TestHost = undefined;
    try t.init(testing.io, .{});
    defer t.deinit();
    try t.loadClean(
        \\local count = 0
        \\jig.tool { name = "chain", advance = function(ctx, args, state)
        \\  assert(ctx.continue == nil and args.n == 7)
        \\  args.n = 0
        \\  count = count + 1
        \\  if state == nil then return false, nil, false end
        \\  if state == false then return nil, nil, {a = { { 9, jig.json.null } }} end
        \\  assert(state.a[1][2] == jig.json.null)
        \\  return state.a[1][1]
        \\end }
        \\jig.tool { extends = "chain", advance = function(ctx, args, state)
        \\  local inner
        \\  if state ~= nil then assert(state.label == "outer") inner = state.inner end
        \\  local r, e, s = ctx.tools.chain.advance(args, inner)
        \\  if e ~= nil then return nil, e end
        \\  if s ~= nil then return r, nil, { label = "outer", inner = s } end
        \\  return r + 1
        \\end }
        \\jig.tool { extends = "chain", advance = function(ctx, args, state)
        \\  return ctx.tools.chain.advance(args, state)
        \\end }
        \\jig.tool { name = "probe_steps", advance = function(ctx)
        \\  local args = {n = 7}
        \\  local r, e, s = ctx.tools.chain.advance(args)
        \\  assert(count == 1 and r == false and e == nil and s.inner == false)
        \\  local values = table.pack(ctx.tools.chain.execute(args))
        \\  assert(count == 4 and values.n == 2 and values[1] == 10 and values[2] == nil)
        \\  return "ok"
        \\end }
    );
    const result = t.call("probe_steps", "{\"background\":false}");
    try testing.expectEqualStrings("ok", result.text);
    const arena = t.dir.arena();
    const ctx = t.callContext();
    const target = t.made.find("chain").?;
    const args = "{\"n\":7}";
    const first = target.evaluate(ctx, arena, args, null);
    try testing.expectEqualStrings("false", first.details_json);
    var journal: Journal = undefined;
    try journal.createMemory(testing.allocator, testing.io, t.dir.root);
    defer journal.close();
    try journal.restart(false, 123, &.{.{
        .id = 1,
        .tool = target.name,
        .args_json = args,
        .state = first.next.?,
    }});
    const bytes = try journal.snapshot(testing.allocator);
    defer testing.allocator.free(bytes);
    var loaded = try Journal.parse(testing.allocator, bytes);
    defer loaded.deinit(testing.allocator);
    const saved = loaded.restart_jobs[0];
    const resumed = t.made.find(saved.tool).?.resumeFrom(ctx, arena, saved.args_json.?, saved.state);
    try testing.expectEqualStrings("10", resumed.details_json);
}

test "Lua scripts preserve job offers and two return values" {
    var t: TestHost = undefined;
    try t.init(testing.io, .{});
    defer t.deinit();
    var jobs: tools.Jobs = .init(testing.allocator, testing.io);
    defer jobs.deinit();
    t.dir.jobs = &jobs;
    t.dir.metadata.agent_id = "s";
    try t.loadClean(
        \\jig.tool { name = "offer", advance = function(ctx, args, state)
        \\  if args.mode == "none" then return end
        \\  if args.mode == "fail" then return nil, "bad" end
        \\  if args.mode == "cycle" then local x = {} x.x = x return nil, nil, x end
        \\  if args.mode == "invalid" then return nil, nil, print end
        \\  if args.mode == "final" then return 0 end
        \\  if state == nil then return nil, nil, false end
        \\  if state == false then
        \\    if args.mode == "state" then return nil, nil, "" end
        \\    return args.value, nil, ""
        \\  end
        \\  if state == "" then return 0, nil, jig.json.null end
        \\  assert(state == jig.json.null)
        \\  return { value = args.value, n = jig.json.null }
        \\end }
        \\jig.tool { name = "manual", advance = function(ctx)
        \\  local step = ctx.tools.offer.advance
        \\  local a = {value = false}
        \\  local r, e, s = step(a)
        \\  assert(r == nil and e == nil and s == false)
        \\  r, e, s = step(a, s)
        \\  assert(r == false and e == nil and s == "")
        \\  r, e, s = step(a, s)
        \\  assert(r == 0 and e == nil and s == jig.json.null)
        \\  r, e, s = step(a, s)
        \\  assert(r.value == false and r.n == jig.json.null and e == nil and s == nil)
        \\  return "manual"
        \\end }
    );
    const script =
        \\local function call(a)
        \\  local t = table.pack(jig.tools.offer(a))
        \\  assert(t.n == 2)
        \\  return t[1], t[2]
        \\end
        \\local function wait(id)
        \\  return assert(jig.tools.job.wait({id = id, timeout = 5}))
        \\end
        \\local r, e = call({mode = "none"})
        \\assert(r == nil and e == nil)
        \\for _, a in ipairs({{}, {background = false}, {background = true}}) do
        \\  for _, mode in ipairs({"fail", "invalid", "cycle", "final", "state"}) do
        \\    a.mode = mode
        \\    r, e = call(a)
        \\    if a.background == true then
        \\      assert(e == nil and r.job and r.result == nil)
        \\      local j = wait(r.job)
        \\      if j.status == "failed" then e = j.error end
        \\      r = j.result
        \\    elseif mode == "state" and a.background == nil then
        \\      assert(r.result == 0)
        \\      r = wait(r.job).result
        \\    end
        \\    if mode == "final" then assert(r == 0 and e == nil)
        \\    elseif mode == "state" then assert(r.n == jig.json.null and e == nil)
        \\    else assert(r == nil and e ~= nil) end
        \\  end
        \\end
        \\for _, value in ipairs({false, "", 0, jig.json.null, {}, jig.json.array(), {job=99}}) do
        \\  local started = assert(call({value=value}))
        \\  assert(jig.json.encode(started.result) == jig.json.encode(value))
        \\  local done = wait(started.job)
        \\  assert(done.status == "completed" and done.result.n == jig.json.null)
        \\  assert(jig.json.encode(done.result.value) == jig.json.encode(value))
        \\end
        \\assert(jig.tools.manual({background=false}) == "manual")
        \\assert(wait(jig.tools.manual({background=true}).job).result == "manual")
        \\return "ok"
    ;
    const args = try std.json.Stringify.valueAlloc(t.dir.arena(), .{ .script = script }, .{});
    const result = t.call("lua", args);
    try testing.expectEqualStrings("ok", result.text);
}

test "ctx.tools.advance returns unwrapped state when callee writes output and names advance in render errors" {
    var t: TestHost = undefined;
    try t.init(testing.io, .{});
    defer t.deinit();
    try t.loadClean(
        \\jig.tool { name = "noisy", advance = function(ctx, args, state)
        \\  if state == nil then
        \\    ctx.output("first line\n")
        \\    return nil, nil, { count = 1, flag = true }
        \\  end
        \\  assert(state.count == 1 and state.flag == true and state["jig:output"] == nil)
        \\  ctx.output("second line\n")
        \\  return { done = state.count + 1 }
        \\end }
        \\jig.tool { name = "caller", advance = function(ctx)
        \\  local r1, e1, s1 = ctx.tools.noisy.advance({})
        \\  assert(r1 == nil and e1 == nil and type(s1) == "table")
        \\  assert(s1.count == 1 and s1.flag == true and s1["jig:output"] == nil)
        \\  local r2, e2, s2 = ctx.tools.noisy.advance({}, s1)
        \\  assert(e2 == nil and s2 == nil and r2.done == 2)
        \\  return "ok"
        \\end, rendercall = function(ctx)
        \\  local ok, err = pcall(ctx.tools.noisy.advance, {})
        \\  assert(not ok and tostring(err):find("ctx.tools.noisy.advance works only in advance", 1, true))
        \\  return "caller"
        \\end }
    );
    const result = t.call("caller", "{}");
    try testing.expect(!result.is_error);
    try testing.expectEqualStrings("ok", result.text);
    const caller = t.made.find("caller").?;
    const rendered = try caller.render_call.?(caller, .{ .cwd = t.dir.root }, t.dir.arena(), "{}");
    try testing.expect(rendered != null);
}
